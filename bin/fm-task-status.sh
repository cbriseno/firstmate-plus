#!/usr/bin/env bash
# Append a worker status, queue an actionable status span, and publish the
# current progress checkpoint in the same report.
# Usage: FM_HOME=<owning-home> fm-task-status.sh <task-id> <state> <note>
#          [--key SLUG] [--card-status TEXT] [--summary TEXT] [--presentation-file FILE]
#          [--review-required SHA OWNER REVIEWER]
#        FM_HOME=<owning-home> fm-task-status.sh <task-id> review-evidence \
#          SHA FOCUS candidate|control -- COMMAND [ARGS...]
# Pass the message as <note>, without a verb, timestamp or colon separator.
# Use --key for a keyed status. A legacy [key=SLUG] at the start of a note
# is accepted and written in the header.
# A pause can name [wait-task=ID] or [wait-task=REMOTE:ID]. The watcher
# forwards task status to the waiting worker's inbox. Local integration
# notices still certify integration or closure. [to=ID] sends any status
# to a task, via the parent channel when the destination is in the parent.
# Workers reporting terminal failure must pass --exhausted-recovery with the
# recovery evidence in <note>. See the worker contract for when to stop.
# A worker reporting blocked must pass --tried 'route one; route two': at least
# two distinct routes it attempted, appended to the note as `[tried: ...]`, so
# a block never rests on a single failed path. Firstmate's own use is exempt.
# Timestamps are generated here. Routine progress stays silent; decisions,
# blockers and terminal events reach the queue even without a watcher.
# To deliver a local-only ship for review, pass --review-required with its
# full committed SHA and the owner and reviewer IDs on working, resolved, or
# paused. The assigned copy must be on a shared branch carrying that commit.
# A task can prepare the delivery on a separate local branch. The
# checked action and its publication receipt precede the status, including a
# pause. If that step fails, retry the same declaration. The saved intent
# verifies the original shared ref even if the copy switched branches. Later
# updates about the same review use ordinary status. A SHA in the note remains prose.
# The check requires the current focal evidence where defined. See
# fm-review-evidence.py for the scope, capture command and evidence paths.
# A secondmate also publishes a terminal result to its parent channel here.
# The watcher backs up interim delivery failures and legacy plain appends.
# An existing progress plan or an explicit presentation option publishes through
# `fm-tasks-axi.sh presentation` after the status, so the checkpoint covers it. FILE is a
# progress input (never data/<id>/presentation.json); the flags override its
# card_status and summary. Without progress in FILE, the current declaration's
# phase and steps are carried forward unchanged. The owner's busy refusal is
# retried once after one second. Exit 3: the status line was recorded but the
# presentation was not confirmed published; never repeat the status line,
# republish with `fm-tasks-axi.sh presentation <id> --presentation-file FILE`.
set -eu
[ -n "${FM_HOME:-}" ] || { echo 'error: FM_HOME is required' >&2; exit 2; }
[ "$#" -ge 3 ] || { sed -n '2,/^set -eu/{ /^set -eu/d; p; }' "$0" >&2; exit 2; }
ID=$1 VERB=$2 NOTE=$3
shift 3
case "$ID" in ''|*[!A-Za-z0-9._-]*) exit 2 ;; esac
SCRIPT_DIR=$(cd -- "${BASH_SOURCE[0]%/*}" && pwd)
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

review_context() {
  local local_meta="$STATE/$ID.meta" git_vars git_var
  # shellcheck source=/dev/null # fm-backend.sh is a canonical lint root.
  declare -F fm_meta_get >/dev/null || . "$SCRIPT_DIR/fm-backend.sh"
  case "$ID" in .|..) return 2 ;; esac
  [ "${FM_TASK_ID:-$ID}" = "$ID" ] &&
    [ "$(fm_meta_get "$local_meta" kind)" = ship ] &&
    [ "$(fm_meta_get "$local_meta" mode)" = local-only ] || return 2
  worktree=$(fm_meta_get "$local_meta" worktree)
  project=$(fm_meta_get "$local_meta" project)
  [[ "$worktree" == /* && "$project" == /* ]] || return 2
  task_data="${FM_DATA_OVERRIDE:-$FM_HOME/data}/$ID"
  # Resolve only from the registered copies, even in a Git hook's environment.
  git_vars=$(git rev-parse --local-env-vars) || return 2
  while IFS= read -r git_var; do unset "$git_var"; done <<< "$git_vars"
}

review_evidence() {
  local operation=$1
  shift
  python3 -I "$SCRIPT_DIR/fm-review-evidence.py" "$operation" "$task_data" "$REVIEW_SHA" "$project" "$worktree" "$@"
}

if [ "$VERB" = review-evidence ]; then
  [ "$#" -ge 4 ] || { echo 'error: usage: review-evidence SHA FOCUS candidate|control -- COMMAND [ARGS...]' >&2; exit 2; }
  review_context || { echo 'error: review evidence requires the assigned local-only ship' >&2; exit 2; }
  REVIEW_SHA=$NOTE
  review_evidence capture "$@"
  exit
fi

case "$VERB" in working|resolved|needs-decision|blocked|paused|done|failed|captain-held) ;; *) echo "error: invalid state '$VERB'; expected working, resolved, needs-decision, blocked, paused, done, failed, or captain-held" >&2; exit 2 ;; esac
PFILE='' OVERRIDES=() PUBLISH=0 EXHAUSTED=0 TRIED='' KEY=''
REVIEW_SHA='' REVIEW_OWNER='' REVIEWER=''
while [ "$#" -gt 0 ]; do
  if [ "$1" = --exhausted-recovery ] && [ "$VERB" = failed ]; then
    EXHAUSTED=1
    shift
    continue
  fi
  [ "$#" -ge 2 ] || { echo "error: $1 requires a value" >&2; exit 2; }
  if [ "$1" = --key ]; then
    [ -z "$KEY" ] && [ -n "$2" ] || { echo 'error: supply one nonempty --key' >&2; exit 2; }
    KEY=$2
    shift 2
    continue
  fi
  if [ "$1" = --review-required ]; then
    if [ "$#" -lt 4 ] || [ -n "$REVIEW_SHA" ] ||
      [[ ! "$2" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ||
         ! "$3" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ||
         ! "$4" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ || "$3" == "$4" ]]; then
      echo 'error: --review-required expects one full lowercase Git SHA and distinct owner and reviewer IDs' >&2
      exit 2
    fi
    case "$VERB" in
      working|resolved|paused) ;;
      *) echo 'error: --review-required applies to a working, resolved, or paused delivery' >&2; exit 2 ;;
    esac
    REVIEW_SHA=$2 REVIEW_OWNER=$3 REVIEWER=$4
    shift 4
    continue
  fi
  if [ "$1" = --tried ] && [ "$VERB" = blocked ]; then
    TRIED=$2
    shift 2
    continue
  fi
  case "$1" in
    --card-status) OVERRIDES+=(card_status "$2") ;;
    --summary) OVERRIDES+=(summary "$2") ;;
    --presentation-file) PFILE=$2; [ -r "$PFILE" ] || { echo "error: cannot read $PFILE" >&2; exit 2; } ;;
    *) echo "error: unknown option $1" >&2; exit 2 ;;
  esac
  PUBLISH=1
  shift 2
done
if [ "$VERB" = failed ] && [ -n "${FM_TASK_ID:-}" ] && [ "$EXHAUSTED" = 0 ]; then
  echo 'error: if authorized work remains, choose a reversible step, record why, and continue. For terminal failure, follow Obstacles and escalation, describe the exhausted recovery in the status note, and pass --exhausted-recovery.' >&2
  exit 2
fi
if [ "$VERB" = blocked ] && [ -n "${FM_TASK_ID:-}" ]; then
  tried_count=$(printf '%s\n' "$TRIED" | tr ';' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | grep -v '^$' | sort -u | wc -l | tr -d '[:space:]')
  if [ "${tried_count:-0}" -lt 2 ]; then
    echo "error: blocked needs --tried 'route one; route two': at least two distinct routes you already attempted to get past it. Try another authorized route first (a different tool, address, account or method), then report all of them." >&2
    exit 2
  fi
  NOTE="$NOTE [tried: $TRIED]"
fi
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
NOTE=${NOTE#"${NOTE%%[![:blank:]]*}"}
if [[ "$NOTE" == '[key='* ]]; then
  if [ -n "$KEY" ] || ! KEY=$(_fm_key_at_note_head "working: $NOTE") || [ -z "$KEY" ]; then
    echo 'error: supply one complete key using --key SLUG' >&2
    exit 2
  fi
  NOTE=${NOTE#"[key=$KEY]"}
  NOTE=${NOTE#"${NOTE%%[![:blank:]]*}"}
fi
[ -z "$KEY" ] || _fm_decision_slug_ok "$KEY" \
  || { echo 'error: --key accepts only letters, digits, periods, underscores and hyphens' >&2; exit 2; }
note_without_stamp=''
_fm_status_unstamped "$NOTE" note_without_stamp
if [[ "$NOTE" == *$'\n'* || "$NOTE" == *$'\r'* || "$NOTE" == '[at='* ]] ||
  { [[ "$note_without_stamp" == *:* ]] && _fm_status_verb_recognized "$(status_line_verb "$NOTE")"; }; then
  echo 'error: pass only the message as one note, without a status header or timestamp. Use --key SLUG for a keyed status.' >&2
  exit 2
fi
if threshold=$(FM_CLASSIFY_PAUSED_VERB=paused status_paused_load1 "$VERB: $NOTE"); then
  check_rc=0
  ceiling=$(FM_CONFIG_OVERRIDE="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}" bash "$SCRIPT_DIR/fm-capacity.sh" --check-load-wait "$threshold") || check_rc=$?
  case "$check_rc" in
    0) echo "error: load1 < $threshold is below the admission ceiling $ceiling; choose another exit condition" >&2; exit 2 ;;
    1) ;;
    *) echo 'error: cannot compare the load wait with admission; repair capacity configuration or choose another exit condition' >&2; exit 2 ;;
  esac
fi
if [ "$VERB" = paused ]; then
  # A wait must name a process of this task's own copy, never another copy's.
  for pid in $(printf '%s' "$NOTE" | grep -Eo '\[wait-pid=[1-9][0-9]*\]' | grep -Eo '[0-9]+' || true); do
    # A process already gone has no owner to confuse; the watcher wakes the worker for it.
    kill -0 "$pid" 2>/dev/null || continue
    own_rc=0
    python3 "$SCRIPT_DIR/fm-worker-processes.py" owns "$STATE/$ID.meta" "$pid" || own_rc=$?
    [ "$own_rc" != 1 ] || { echo "error: [wait-pid=$pid] is not a process of this task's own copy; start your own run and declare its PID (echo \$! after launching it in the background)" >&2; exit 2; }
  done
fi
# A scout must route its recommendations before announcing completion.  Use the
# same inventory gate as teardown, without changing historical status records.
if [ "$VERB" = "done" ] && [ -f "$STATE/$ID.meta" ]; then
  # shellcheck source=bin/fm-backend.sh
  . "$SCRIPT_DIR/fm-backend.sh"
  if [ "$(fm_meta_get "$STATE/$ID.meta" kind)" = scout ]; then
    if ! FM_STATE_OVERRIDE="$STATE" bash "$SCRIPT_DIR/fm-captain-hold.sh" verify-followups "$ID" >/dev/null; then
      echo "error: scout $ID must inventory its recommendations before done; ask Firstmate to register follow-up tasks or decisions, then record them with fm-captain-hold.sh followups (use --none only when no recommendation remains)." >&2
      exit 1
    fi
  fi
fi
# shellcheck source=bin/fm-task-dependency-lib.sh
. "$SCRIPT_DIR/fm-task-dependency-lib.sh"
FILE="$STATE/$ID.status"
wait_lock='' review_lock=''
release_status_locks() {
  if [ -n "$review_lock" ]; then fm_lock_release "$review_lock"; fi
  if [ -n "$wait_lock" ]; then fm_lock_release "$wait_lock"; fi
}

prepare_review_intent() (
  review_ref_error() {
    echo "error: $REVIEW_SHA must match the assigned copy and shared branch on first delivery, or the verified shared branch on retry" >&2
    exit 2
  }
  review_context || review_ref_error
  folder="$STATE/review-deliveries/$ID"
  intent="$folder/$REVIEW_SHA"
  saved=0
  if [ -e "$intent" ] || [ -L "$intent" ]; then
    [ -f "$intent" ] && [ ! -L "$intent" ] && IFS= read -r ref < "$intent" || return 1
    if ! printf '%s\n' "$ref" "$project" "$event" | cmp -s - "$intent"; then
      echo "error: review for $REVIEW_SHA already has a different description or delivery" >&2
      return 1
    fi
    saved=1
  else
    ref=$(git -C "$worktree" symbolic-ref --quiet HEAD) || review_ref_error
    [ "$(git -C "$worktree" rev-parse --verify --quiet 'HEAD^{commit}')" = "$REVIEW_SHA" ] || review_ref_error
  fi
  case "$ref" in refs/heads/*) ;; *) review_ref_error ;; esac
  [ "$(git -C "$project" rev-parse --verify --quiet "$ref^{commit}")" = "$REVIEW_SHA" ] || review_ref_error
  # A confirmed delivery is history. Check evidence before staging a new
  # intent or retrying an interrupted publication.
  [ "$review_recorded" = 1 ] || review_evidence verify || return $?
  [ "$saved" = 0 ] || return 0
  mkdir -p "$folder" || return 1
  tmp=$(mktemp "$folder/.intent.XXXXXX") || return 1
  if ! printf '%s\n' "$ref" "$project" "$event" > "$tmp" || ! _fm_atomic_replace "$tmp" "$intent"; then
    rm -f -- "$tmp"
    return 1
  fi
)

publish_review() {
  local key="review-$REVIEW_SHA" lookup=0
  if status_event_recorded "$FILE" "$event"; then
    review_recorded=1
  elif [ -f "$FILE" ]; then
    grep -Eq "^[^:]* \[review-action=$key\]" "$FILE" || lookup=$?
    case "$lookup" in
      0) echo "error: review for $REVIEW_SHA already has a different delivery" >&2; return 2 ;;
      1) ;;
      *) return 1 ;;
    esac
  fi
  prepare_review_intent || return $?
  FM_STATE_OVERRIDE="$STATE" bash "$SCRIPT_DIR/fm-primary-action.sh" open "$ID" "$key" \
    "Review $REVIEW_SHA (owner=$REVIEW_OWNER, reviewer=$REVIEWER)" --require-check || {
    echo "error: review action $key was not published, retry the same delivery" >&2
    return 1
  }
}

# A ready tip named only in a status note never reaches firstmate: on 11 Dec a
# ready code-red batch sat unintegrated for over 40 minutes after two working
# lines named it. Remind the worker in the same call, from structure alone.
# It runs in its own subshell so the libraries it loads never reach the rest.
remind_unannounced_ready_tip() (
  local meta="$STATE/$ID.meta" project branch base tip token action
  [ -z "$REVIEW_SHA" ] || return 0
  case "$VERB" in working|paused|resolved) ;; *) return 0 ;; esac
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 0
  # shellcheck source=/dev/null # fm-backend.sh is a canonical lint root.
  declare -F fm_meta_get >/dev/null || . "$SCRIPT_DIR/fm-backend.sh"
  [ "$(fm_meta_get "$meta" kind)" = ship ] || return 0
  project=$(fm_meta_get "$meta" project)
  branch=$(fm_meta_get "$meta" branch)
  [ -n "$branch" ] || branch=fm/$ID
  [ -d "$project" ] || return 0
  tip=$(git -C "$project" rev-parse --verify --quiet "refs/heads/$branch^{commit}" 2>/dev/null) || return 0
  for token in $(printf '%s' "$NOTE" | grep -Eo '[0-9a-f]{7,64}' || true); do
    [ "${tip#"$token"}" != "$tip" ] || continue
    base=$(fm_meta_get "$meta" base_branch)
    if [ -z "$base" ]; then
      # shellcheck source=bin/fm-tangle-lib.sh
      declare -F fm_default_branch >/dev/null || . "$SCRIPT_DIR/fm-tangle-lib.sh"
      base=$(fm_default_branch "$project") || return 0
    fi
    ! git -C "$project" merge-base --is-ancestor "$tip" "refs/heads/$base" 2>/dev/null || return 0
    for action in "$STATE/primary-actions/$ID"/*; do
      [ ! -f "$action" ] || return 0
    done
    printf 'note: %s is the unintegrated tip of %s, and a status note never reaches firstmate. If it is ready while you keep working, open a primary action: bin/fm-primary-action.sh open %s <key> <reviewed SHA with its evidence>.\n' \
      "${tip:0:12}" "$branch" "$ID" >&2
    return 0
  done
)

if [ "$VERB" = paused ] && dependency=$(status_wait_task_id "$NOTE"); then
  scope=$(fm_dependency_scope "$dependency") || {
    echo "error: cannot locate dependency $dependency; use [wait-task=REMOTE:ID] for a registered remote home" >&2
    exit 2
  }
  NOTE=${NOTE/"[wait-task=$dependency]"/"[wait-task=$scope]"}
  wait_lock="$STATE/.task-dependency-declaration.lock"
  fm_lock_acquire_wait "$wait_lock" || exit 1
  trap release_status_locks EXIT
  if cycle=$(fm_dependency_cycle "$ID" "$scope"); then
    printf 'error: task waits form a cycle through %s\n%s\n' "$cycle" \
      "$(last_status_line "$STATE/$dependency.status")" >&2
    exit 2
  fi
fi
review_fields='' review_recorded=0
if [ -n "$REVIEW_SHA" ]; then
  if [[ "$KEY" =~ ^steer-([0-9]{1,16})$ ]] &&
    [ -f "$STATE/$ID.inbox/.reserved-work/${BASH_REMATCH[1]}.msg.json" ]; then
    echo 'error: declare the review separately from first work or wait for a reserved steer' >&2
    exit 2
  fi
  lock="$STATE/.review-status-$ID.lock"
  fm_lock_acquire_wait "$lock" || exit 1
  review_lock=$lock
  trap release_status_locks EXIT
  review_fields=" [review-action=review-$REVIEW_SHA] [review-owner=$REVIEW_OWNER] [reviewer=$REVIEWER]"
fi
event="$VERB${KEY:+ [key=$KEY]}$review_fields: $NOTE"
if [ -n "$REVIEW_SHA" ]; then
  publish_review || exit $?
  [ "$review_recorded" = 0 ] || exit 0
fi
line=$(status_stamp_line "$event")
printf '%s\n' "$line" >> "$FILE"
release_status_locks
trap - EXIT
# Record only the committed state. The task's note stays in its status file.
# shellcheck source=bin/fm-diag.sh
if . "$SCRIPT_DIR/fm-diag.sh" 2>/dev/null; then
  fm_diag_emit task.state task="$ID" state="$VERB" 2>/dev/null || :
fi
if [[ "$NOTE" =~ [0-9a-f]{7} ]]; then remind_unannounced_ready_tip || :; fi
fm_dependency_addressed "$ID" "$line" upstream-local || {
  fm_wake_append check "dependency-delivery:$ID" "check: addressed status delivery failed: $line"
}
record='' decision=0 status_error=0 rc=0 wake_rc=0
status_span_first_actionable_record "$FILE" "$(fm_wake_signal_seen_size "$STATE" "$FILE")" record decision status_error || rc=$?
if [ "$rc" = 2 ]; then
  wake_rc=1
elif [ -n "$record" ]; then
  endpoint=${record%%$'\t'*}; rest=${record#*$'\t'}; ident=${rest%%$'\t'*}
  if [ "$rc" = 0 ] || [ "$decision" = 1 ]; then
    reason="signal: $FILE"
    if [ "$decision" = 1 ]; then reason="needs-decision: $FILE"; fi
    case "$VERB" in needs-decision|blocked|captain-held) reason="needs-decision: $FILE" ;; esac
    [ "$status_error" = 0 ] || reason="needs-decision: status-error: $FILE"
    fm_wake_append signal "$ID.status" "$reason"
    # Commit only the snapshot actually queued, so a concurrent append stays unread.
    fm_wake_status_seen_commit "$STATE" "$FILE" "$endpoint" "$ident"
  fi
fi
case "$VERB" in
  done|failed)
    if [ -e "$FM_HOME/.fm-secondmate-home" ] || [ -f "${FM_DATA_OVERRIDE:-$FM_HOME/data}/.delegations/$ID" ]; then
      # shellcheck source=bin/fm-timeout-lib.sh
      . "$SCRIPT_DIR/fm-timeout-lib.sh"
      fm_run_timed 10 "$SCRIPT_DIR/fm-inactive-reconcile.sh" report "$ID" --try-lock >/dev/null || true
    fi ;;
esac
CONFIG=${FM_CONFIG_OVERRIDE:-$FM_HOME/config}
[ ! -e "$CONFIG/fleet-ledger" ] || "$SCRIPT_DIR/fm-fleet-ledger.sh" appended "$CONFIG" "$FILE" >/dev/null 2>&1 || true
[ "$PUBLISH" = 1 ] || [ -f "${FM_DATA_OVERRIDE:-$FM_HOME/data}/$ID/presentation.json" ] || exit "$wake_rc"
python3 - "$SCRIPT_DIR/fm-tasks-axi.sh" "$ID" "$PFILE" "$PUBLISH" ${OVERRIDES[@]+"${OVERRIDES[@]}"} <<'PY' || exit 3
import json, os, subprocess, sys, tempfile, time
tool, task, source, explicit = sys.argv[1:5]
def owner(*args):
    return subprocess.run([tool, 'presentation', task, *args], capture_output=True, text=True)
value = {}
if source:
    with open(source, encoding='utf-8') as stream:
        value = json.load(stream)
    if not isinstance(value, dict):
        sys.exit('fm-task-status: presentation input must be a JSON object')
if 'progress' not in value:
    read = owner('--json')
    current = json.loads(read.stdout).get('presentation') or {} if read.returncode == 0 else {}
    if current.get('progress'):
        value['progress'] = current['progress']
        if current.get('phase') and 'phase' not in value:
            value['phase'] = current['phase']
    elif explicit == '0':
        if read.returncode != 0:
            sys.stderr.write(read.stderr)
            sys.exit('fm-task-status: status recorded; progress could not be read - do not repeat the status line')
        sys.exit(0)
value.update(zip(sys.argv[5::2], sys.argv[6::2]))
fd, path = tempfile.mkstemp(prefix='fm-task-status.', suffix='.json')
with os.fdopen(fd, 'w', encoding='utf-8') as stream:
    json.dump(value, stream, ensure_ascii=False)
try:
    for attempt in (0, 1):
        run = owner('--presentation-file', path)
        try:
            result = json.loads(run.stdout)
        except ValueError:
            result = {}
        busy = run.stderr.startswith('work mutation busy:') or result.get('code') == 'busy'
        if not busy or attempt:
            break
        time.sleep(1)
finally:
    os.unlink(path)
sys.stdout.write(run.stdout)
sys.stderr.write(run.stderr)
lifecycle = (result.get('lifecycle') or {}).get('evidence') or {}
if (run.returncode != 0 or result.get('ok') is not True or result.get('state') != 'published'
        or (result.get('evidence') or {}).get('available') is not True
        or ('progress' in value and lifecycle.get('current') is not True)):
    sys.exit('fm-task-status: status recorded; presentation not confirmed published - do not repeat the status line')
PY
exit "$wake_rc"
