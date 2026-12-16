#!/usr/bin/env bash
# Hook and watcher halves of the attended primary's terminal wake.
# The turn record binds a hook boundary to the session-lock process identity.
# The watcher keeps only the latest eligible row and the last attempted row.
# Neither record consumes a notice. The normal drain and ACK own that.

fm_primary_wake_record() {  # <path> <fields...>
  local path=$1 tmp
  shift
  tmp=$(mktemp "$path.XXXXXX") || return 1
  local IFS=$'\t'
  if ! { printf '%s\n' "$*" > "$tmp" && mv -f -- "$tmp" "$path"; }; then
    rm -f -- "$tmp"
    return 1
  fi
}

# Primary-owned backlog work is separate from worker admission. The canonical
# work order excludes holds and open prerequisites. Never turn these ids into
# spawn commands; the primary owns the next action or a recorded impediment.
fm_primary_backlog_candidate() {  # <continuations JSON>
  local ids task current
  ids=$(jq -er '.primary_tasks | if type == "array" then
      map(select(.state == "queued" or .state == "in_flight") | .id) | join("\n")
    else error("invalid primary work projection") end' <<< "$1") || return 2
  [ -n "$ids" ] || return 1
  _fm_wake_require_classify || return 2
  while IFS= read -r task; do
    case "$task" in ''|[!A-Za-z0-9]*|*[!A-Za-z0-9._-]*) continue ;; esac
    fm_task_notice_paused "$task" && continue
    current=$(status_current_line "$STATE/$task.status" primary) || return 2
    case "$(status_line_verb "$current")" in paused|blocked|needs-decision|captain-held|failed) continue ;; esac
    printf '%s\n' "$task"
    return 0
  done <<< "$ids"
  return 1
}

fm_primary_backlog_tick() {
  local task queued rc=0 marker="$STATE/.primary-backlog-next" prior='' phase stopped owner identity interval now
  fm_primary_plan_review_tick "$1" || return 1
  task=$(fm_primary_backlog_candidate "$1") || rc=$?
  [ "$rc" -le 1 ] || return 1
  queued=$(jq -er '.tasks | if type == "array" then
    map(select(.state == "queued") | .id) | join(" ")
    else error("invalid queued work projection") end' <<< "$1") || return 1
  fm_epoch_seconds_to now
  fm_primary_wake_record "$STATE/.primary-continuations" "$now" "${task:--}" "${queued:--}" || return 1
  if [ "$rc" -eq 1 ]; then
    rm -f -- "$marker"
    fm_obligation_clear primary-backlog
    return
  fi
  [ ! -f "$marker" ] || IFS= read -r prior < "$marker" || :
  if [ "$prior" != "$task" ]; then fm_primary_wake_record "$marker" "$task" || return 1; fi
  [ -r "$STATE/.primary-turn" ] || return 0
  IFS=$'\t' read -r phase stopped owner identity < "$STATE/.primary-turn" || return 1
  [ "$phase" = idle ] && [ "$(cat "$STATE/.lock" 2>/dev/null)" = "$owner" ] &&
    [ -n "$identity" ] && [ "$(fm_pid_identity "$owner")" = "$identity" ] || return 0
  interval=$(fm_obligation_interval) || return 1
  # Leave a polling round before the 15-minute attention limit.
  [ "$interval" -le 840 ] || interval=840
  fm_obligation_observe primary-backlog primary-work "$task" \
    "primary-owned work remains eligible: $task; verify its next deliverable or record the dependency in its backlog row" \
    "$marker" "$task" '' "$interval"
}

fm_primary_plan_review_tick() {  # <continuations JSON>
  local tasks task count=0 batch
  fm_autodispatch_paused "$STATE" && return 0
  tasks=$(jq -r '.alignment_review // {} | to_entries[] | select(.value.review_due) | .key' <<< "$1") || return 1
  while IFS= read -r task; do
    [ -n "$task" ] || continue
    fm_task_notice_paused "$task" && continue
    count=$((count + 1))
  done <<< "$tasks"
  if [ "$count" -eq 0 ]; then
    fm_obligation_clear plan-alignment
    return
  fi
  # One standing obligation covers every due review. Its identity is fixed so
  # neither a verdict nor a newly due task restarts its deadline: on 8 Dec the
  # list changed every few minutes, each change reopened it, and its reminder
  # never fired. The reminder states the current count.
  # Only the primary records a verdict, but reading every task against the plan
  # is worker work: on 8 Dec 45 tasks released from old holds waited on one
  # primary reviewing them one at a time while eight lanes stood free.
  batch=''
  [ "$count" -le 3 ] || batch="; with more than three, do not review them one by one: dispatch one scout that reviews them all in one pass and returns one JSON verdict per line {expected_rev, task, task_revision, aligned, reason} taken from bin/fm-tasks-axi.sh work plan.status --task, and apply each line with bin/fm-tasks-axi.sh work plan.review"
  # The notice names whose verdict it is: on 9 Dec the remote host secondmate's
  # primary waited three hours for an "authorized lift" of these pauses,
  # while its plan reviews kept its own returned task parked.
  # The key must not start with a per-task prefix (work-, wait-, status-...):
  # obligation_status_tick in bin/fm-watch.sh clears those when no task record
  # matches the rest of the key. Under work-plan-alignment every status pass
  # deleted this obligation before its deadline, so it never reached the
  # primary.
  fm_obligation_observe plan-alignment plan-alignment due-reviews \
    "$count tasks older than seven days await review against the current plan; read bin/fm-tasks-axi.sh work plan.status. You record these verdicts as the primary of this home, a secondmate home included: they need no captain or parent authorization$batch"
}

# Older preserving closes did not distinguish a finished report from a
# draft. A timer may resume explicitly pending work. It cannot adjudicate
# a retained result, even when the review list predates an upgrade.
fm_primary_preserved_review() {  # <task data directory> <hold reason>
  local dir=$1 reason=$2 saved branch
  case "$reason" in
    'Preserved branch '*' requires continued work') ;;
    *) return 1 ;;
  esac
  saved="$dir/preserved-branch.json"
  [ -f "$saved" ] && [ ! -L "$saved" ] && [ ! -L "$dir" ] || return 0
  branch=${reason#Preserved branch }
  branch=${branch% requires continued work}
  case "$(jq -er --arg ref "$branch" '
    select(.schema == "fm-preserved-branch.v1" and .branch == $ref)
    | .scout_disposition // "legacy"' "$saved" 2>/dev/null)" in
    pending) return 1 ;;
    legacy)
      [ -s "$dir/report.md" ] || [ -s "$dir/report.html" ] || return 1 ;;
  esac
  return 0
}

# An external hold states its condition in words. Nothing in code rechecks it
# unless it carries a date (hold --until, a gate that lifts on that date) or a
# primary action linked with `work wait.primary`. On 8 Dec 82 rows waited that
# way, some since 15 Nov: preserved branches and delivery residuals parked by
# teardown, checks the primary meant to make itself, acceptance windows long
# past. Twelve lanes ran three workers, and asking the primary to settle them
# only got their reasons rewritten. An undated external hold now lasts one
# FM_HOLD_REVIEW_SECS (3600) from when the watcher first saw it, whatever its
# reason says later: the watcher dates it today, the gate lifts, and ready work
# dispatches the task, whose worker checks the recorded reason. A longer wait
# needs a date. A reason naming the captain goes to the primary instead, to
# become a captain hold or be released. The watcher relists held rows at most
# every FM_HOLD_REVIEW_POLL_SECS (300), records first sightings in
# state/.hold-review and releases at most FM_HOLD_RELEASE_BATCH (12) per pass.
# A row behind an open dependency waits for it first.
fm_primary_hold_review_tick() {
  local seen="$STATE/.hold-review" window=${FM_HOLD_REVIEW_SECS:-3600} poll=${FM_HOLD_REVIEW_POLL_SECS:-300}
  local data=${FM_DATA_OVERRIDE:-$FM_HOME/data} now refreshed='' rows id first blocked due='' named='' count=0
  local batch=${FM_HOLD_RELEASE_BATCH:-12} reason today released='' left=0 preserved=''
  case "$window" in ''|*[!0-9]*) window=3600 ;; esac
  case "$batch" in ''|*[!0-9]*) batch=12 ;; esac
  case "$poll" in ''|*[!0-9]*) poll=300 ;; esac
  fm_autodispatch_paused "$STATE" && return 0
  fm_epoch_seconds_to now
  [ ! -f "$seen" ] || { IFS= read -r refreshed < "$seen" || :; }
  refreshed=${refreshed#\# }
  case "$refreshed" in ''|*[!0-9]*) refreshed=0 ;; esac
  if [ "$((now - refreshed))" -ge "$poll" ]; then
    rows=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" FM_DATA_OVERRIDE="$data" \
      fm_run_timed 15 bash "$SCRIPT_DIR/fm-tasks-axi.sh" list --state held \
      --fields hold_kind,hold_reason,hold_until,blocked --limit 1000000 2>/dev/null) || return 1
    python3 -B -c '
import csv, hashlib, json, os, re, sys, tempfile
seen, structure, now, state = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]
columns, want, rows = None, None, []
empty_count = empty_list = False
for line in sys.stdin:
    if columns is None:
        empty_count |= line.strip() == "count: 0"
        empty_list |= line.strip() == "tasks: 0 held tasks in this backlog"
    header = re.match(r"tasks\[(\d+)\]\{([^}]*)\}:", line)
    if header:
        want, columns = int(header.group(1)), header.group(2).split(",")
    elif columns is not None and line.startswith("  "):
        rows.append(dict(zip(columns, next(csv.reader([line.strip()], escapechar="\\")))))
    elif columns is not None:
        break
required = {"id", "state", "hold_kind", "hold_reason", "hold_until", "blocked"}
# The canonical CLI omits the table header for an empty held list.
if want is None and empty_count and empty_list and not rows:
    want, columns = 0, required
if want is None or len(rows) != want or not required <= set(columns):
    sys.exit(1)
try:
    with open(structure) as f:
        waits = json.load(f).get("primary_waits") or {}
except FileNotFoundError:
    waits = {}
old = {}
try:
    with open(seen) as f:
        for line in f:
            fields = line.rstrip("\n").split("\t")
            if len(fields) >= 4 and fields[2].isdigit():
                old[fields[0]] = (fields[1], int(fields[2]))
except FileNotFoundError:
    pass
def worker_live(task):
    # A started task whose worker is gone or confirmed parked has no one
    # left to clear its hold: on 8 Dec 1.7 sat held for a review whose
    # favorable verdict lay unread in its parked worker inbox.
    if not os.path.exists(os.path.join(state, task + ".meta")):
        return False
    try:
        with open(os.path.join(state, task + ".parked")) as f:
            phases = [line.strip()[len("park_phase="):] for line in f if line.startswith("park_phase=")]
    except FileNotFoundError:
        return True
    return not phases or phases[-1] != "parked"
kept = []
for row in rows:
    task, reason = row["id"], row["hold_reason"]
    if (row["state"] not in ("queued", "in_flight") or row["hold_kind"] != "external" or row["hold_until"] not in ("", "-")
            or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", task)
            or (row["state"] == "in_flight" and worker_live(task))):
        continue
    linked = waits.get(task)
    if isinstance(linked, dict) and isinstance(linked.get("hold"), dict) and linked["hold"].get("reason") == reason:
        continue
    digest = hashlib.sha256(reason.encode()).hexdigest()[:16]
    first = old[task][1] if task in old else now
    kept.append((first, len(kept), task, digest, "0" if row["blocked"] == "no" else "1",
                 " ".join(reason.split())))
fd, tmp = tempfile.mkstemp(prefix=".hold-review.", dir=os.path.dirname(seen))
with os.fdopen(fd, "w") as f:
    f.write("# %d\n" % now)
    for first, _, task, digest, blocked, reason in sorted(kept):
        f.write("%s\t%s\t%d\t%s\t%s\n" % (task, digest, first, blocked, reason))
os.replace(tmp, seen)
' "$seen" "$data/work-structure.json" "$now" "$STATE" <<< "$rows" || return 1
  fi
  [ -f "$seen" ] || return 0
  today=$(date +%Y-%m-%d)
  {
    IFS= read -r _ || :
    while IFS=$'\t' read -r id _ first blocked reason; do
      [ "$blocked" = 0 ] && [ "$((now - first))" -ge "$window" ] || continue
      fm_task_notice_paused "$id" && continue
      if fm_primary_preserved_review "$data/$id" "$reason"; then
        preserved+=" $id"
        continue
      fi
      case "$reason" in
        *[Cc]apit[aá]n*|*[Cc]aptain*)
          due+=" $id"
          count=$((count + 1))
          [ "$count" -gt 5 ] || named+="${named:+, }$id"
          continue
          ;;
      esac
      if [ "$batch" -le 0 ]; then
        left=$((left + 1))
        continue
      fi
      if [ -n "$reason" ] && FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" FM_DATA_OVERRIDE="$data" \
        fm_run_timed 30 bash "$SCRIPT_DIR/fm-tasks-axi.sh" hold "$id" --kind external --reason "$reason" --until "$today" \
        </dev/null >/dev/null 2>&1; then
        released+=" $id"
        batch=$((batch - 1))
      else
        left=$((left + 1))
      fi
    done
  } < "$seen"
  if [ -n "$released" ]; then
    if [ "$left" -gt 0 ]; then released+=" ($left left for the next pass)"; fi
    triage_log "released undated external holds after $((window / 60)) min:$released"
    # Rows dated now leave the review at the next relisting.
    printf '# 0\n' > "$seen.tmp" && tail -n +2 "$seen" >> "$seen.tmp" && mv "$seen.tmp" "$seen"
  fi
  if [ -n "$preserved" ]; then
    fm_obligation_observe preserved-review preserved-review "$preserved" \
      "Review the saved report and branch before releasing these preserved tasks:$preserved. Mark verified work complete or explicitly release remaining work." || return 1
  else
    fm_obligation_clear preserved-review || return 1
  fi
  if [ "$count" -eq 0 ]; then
    fm_obligation_clear hold-review
    return
  fi
  fm_obligation_observe hold-review hold-review "$due" \
    "$count external holds that name the captain have gone $((window / 60)) min or more with no condition code can check (oldest: $named); for each, open a captain hold with bin/fm-captain-hold.sh if it waits on a decision of the captain, otherwise date it with hold --until or release it"
}

fm_primary_backlog_handoff() (  # <task or unreadable> <reason>
  local task=$1 reason=$2 key="primary-work:continue:$1"
  fm_lock_acquire_wait_max "$FM_WAKE_QUEUE_LOCK" 5 || return 1
  trap 'fm_lock_release "$FM_WAKE_QUEUE_LOCK"' EXIT
  if [ -f "$FM_WAKE_QUEUE" ] && awk -F '\t' -v key="$key" '$3 == "check" && $4 == key {found=1; exit} END {exit !found}' "$FM_WAKE_QUEUE"; then
    return 0
  fi
  fm_wake_append_locked check "$key" "$reason"
)

# Only the primary writes briefs, and autodispatch launches only briefed work.
# The watcher's ready-dispatch obligation stands while lanes are free and a
# queued task has no brief; past FM_READY_DISPATCH_STOP_SECS (600) the primary
# writes briefs before ending a turn, ahead of its own eligible work, instead
# of leaving the lanes idle.
fm_primary_ready_dispatch_due() {
  local file="$STATE/.obligation-ready-dispatch" first='' grace=${FM_READY_DISPATCH_STOP_SECS:-600} now
  case "$grace" in ''|*[!0-9]*) grace=600 ;; esac
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  IFS= read -r first < "$file" || return 1
  case "$first" in ''|*[!0-9]*) return 1 ;; esac
  fm_epoch_seconds_to now
  [ $((now - first)) -ge "$grace" ] || return 1
  FM_PRIMARY_READY_DISPATCH_MINUTES=$(((now - first) / 60))
}

# A watcher poll owns this projection. During a cold start or a board edit,
# the guard gives the next poll a chance to recalculate before naming a duty.
fm_primary_continuations_read() {
  local projection="$STATE/.primary-continuations" observed now
  local data=${FM_DATA_OVERRIDE:-$FM_HOME/data} source
  FM_PRIMARY_CONTINUATION='' FM_PRIMARY_QUEUED=''
  [ -s "$projection" ] && [ ! -L "$projection" ] || return 1
  [ ! -f "$FM_HOME/.tasks.toml" ] || [ -r "$data/backlog.md" ] || return 1
  for source in "$data" "$data/backlog.md" "$data/work-structure.json" "$data/projects.md"; do
    [ ! "$source" -nt "$projection" ] || return 1
  done
  # shellcheck disable=SC2034 # The post-install reader uses FM_PRIMARY_QUEUED.
  IFS=$'\t' read -r observed FM_PRIMARY_CONTINUATION FM_PRIMARY_QUEUED < "$projection" || return 1
  [[ "$observed" =~ ^[0-9]+$ ]] || return 1
  fm_epoch_seconds_to now
  [ "$now" -ge "$observed" ] && [ "$((now - observed))" -lt 300 ]
}

fm_primary_backlog_stop() {  # <continued:0|1>; 2 requests the first continuation
  local continued=${1:-0} task reason known="$STATE/.primary-backlog-next" rc=0
  if [ "$continued" = 0 ] && [ -f "$STATE/.primary-action-code-red" ]; then
    printf '%s\n' 'FIRSTMATE FAULT: settle the overdue primary-action batch. Run bin/fm-primary-action.sh pending, then resolve with evidence or assign the open keys before ordinary work.' >&2
    return 2
  fi
  [ ! -L "$known" ] || return 0
  # Idle lanes waiting on a brief come first: on 10 Dec three Stops sent the
  # primary back to its own task while a brief stood nine minutes overdue.
  if fm_primary_ready_dispatch_due; then
    rc=3
  elif [ ! -s "$known" ] && [ ! -f "$FM_HOME/.tasks.toml" ]; then
    rc=1
  elif fm_primary_continuations_read; then
    task=$FM_PRIMARY_CONTINUATION
    case "$task" in ''|-|[!A-Za-z0-9]*|*[!A-Za-z0-9._-]*) return 0 ;; esac
    fm_task_notice_paused "$task" && return 0
  elif fm_watcher_healthy "$STATE" "$SCRIPT_DIR/fm-watch.sh" "${FM_GUARD_GRACE:-300}" "$FM_HOME"; then
    return 0
  else
    rc=2
  fi
  case "$rc" in
    0) reason="Primary-owned work remains eligible: $task. Take its next authorized step, verify its result, or record the specific dependency with its owner." ;;
    1) return 0 ;;
    3) task=ready-dispatch
       reason="Lanes are free and queued work has waited $FM_PRIMARY_READY_DISPATCH_MINUTES min for a brief, which only you write: brief the highest-priority queued tasks with bin/fm-brief.sh so autodispatch launches them, or hold the rows not meant for dispatch." ;;
    *) task=unreadable
       reason='The watcher has no current continuation view. Restore supervision so it can check the backlog before ordinary work.' ;;
  esac
  if [ "$continued" = 1 ]; then
    fm_primary_backlog_handoff "$task" "check: $reason" ||
      printf '%s\n' "Could not record the watcher handoff. $reason" >&2
    return 0
  fi
  if [ "$rc" -ne 0 ]; then
    fm_primary_backlog_handoff "$task" "check: $reason" || :
  fi
  printf '%s\n' "$reason" >&2
  return 2
}

fm_primary_turn_record() {  # <active|idle|failed>
  local owner identity
  read -r owner < "$STATE/.lock" || return 1
  fm_pid_identity "$owner" identity || return 1
  fm_primary_turn_record_for_owner "$1" "$owner" "$identity"
}

# Every turn-record writer rechecks its owner and writes under one short lock
# of its own. A new owner writes only after it holds the session lock, so an
# outgoing owner's record either lands first and is replaced, or sees the new
# owner and is refused. The session-lock claim is not used: the Claude Stop
# delivery holds it for seconds, and the turn end must not wait on it.
fm_primary_turn_record_for_owner() (  # <phase> <verified-pid> <verified-identity>
  local current observed_identity lock="$STATE/.primary-turn.lock"
  fm_lock_acquire_wait_max "$lock" 5 || return 1
  trap 'fm_lock_release "$lock"' EXIT
  IFS= read -r current 2>/dev/null < "$STATE/.lock" &&
    [ "$current" = "$2" ] && [ -n "$3" ] &&
    fm_pid_identity "$current" observed_identity && [ "$observed_identity" = "$3" ] || return 1
  fm_primary_turn_write "$1" "$2" "$3"
)

# A Stop hook that runs past its native timeout is killed before it records
# the turn's end, and the primary then reads busy until its next prompt, which
# only this wake would send. Codex records the end in its rollout after the
# Stop hooks, so a turn still recorded active a minute after it began is
# checked there, at most once a minute.
fm_primary_turn_backstop() {  # <active-since> <owner-pid> <owner-identity>
  local now ended workspace
  fm_epoch_seconds_to now
  [ "$((now - $1))" -ge 60 ] && [ "$now" -ge "${FM_PRIMARY_TURN_BACKSTOP_AFTER:-0}" ] || return 0
  FM_PRIMARY_TURN_BACKSTOP_AFTER=$((now + 60))
  workspace=$(cd "$FM_HOME" 2>/dev/null && pwd -P) || return 0
  ended=$(python3 "$SCRIPT_DIR/fm-codex-activity.py" primary-turn-end "$2" "$workspace" 2>/dev/null) || return 0
  [[ "$ended" =~ ^[0-9]+$ ]] && [ "$ended" -ge "$1" ] || return 0
  fm_primary_turn_record_for_owner idle "$2" "$3"
}

fm_primary_turn_write() {  # <phase> <pid> <identity>
  local now
  fm_epoch_seconds_to now
  fm_primary_wake_record "$STATE/.primary-turn" "$1" "$now" "$2" "$3"
}

# UserPromptSubmit retains only the native relay checker's input, bound to
# the active turn. Never retain the prompt or the rest of the hook payload.
fm_primary_relay_input() {
  local phase started owner identity payload
  IFS=$'\t' read -r phase started owner identity < "$STATE/.primary-turn" || return 1
  [ "$phase" = active ] || return 1
  payload=$(jq -ce 'select(.transcript_path | type == "string" and startswith("/"))
    | {transcript_path, cwd, context_window}' 2>/dev/null) || return 1
  fm_primary_wake_record "$STATE/.primary-relay-input" "$started" "$owner" "$identity" "$payload"
}

# The watcher owns classification and the relay timer. Claude can enter an
# automatic continuation without a prompt hook, using the same transcript.
# The drain still rechecks eligibility under its lock before consuming rows.
fm_primary_active_turn_tick() {
  local owner identity current now sampled='' binding='' control_file
  local notice="$STATE/.primary-wake-reminder" turn="$STATE/.primary-turn"
  [ -r "$turn" ] || return 0
  IFS=$'\t' read -r _ _ owner identity < "$turn" || return 0
  [ -n "$identity" ] &&
    IFS= read -r current 2>/dev/null < "$STATE/.lock" && [ "$current" = "$owner" ] || return 0
  [ -s "$FM_WAKE_QUEUE" ] || [ -f "$FM_HOME/config/relay-lite.json" ] || return 0
  [ "$(fm_pid_identity "$owner")" = "$identity" ] || return 0
  fm_epoch_seconds_to now
  binding=$owner$'\t'$identity
  if [ -s "$FM_WAKE_QUEUE" ]; then
    IFS=$'\t' read -r sampled current 2>/dev/null < "$notice" || :
    for control_file in .wake-queue .main-eligible-rows .branch-eligible-rows .branch-eligible-owner .pause-general; do
      # With coarse file clocks a new claim can have the same timestamp as
      # the cached reminder. Reuse it only if it is strictly newer.
      if [ -e "$STATE/$control_file" ] && [ ! "$notice" -nt "$STATE/$control_file" ]; then
        sampled=
        break
      fi
    done
    if ! [[ "$sampled" =~ ^[0-9]+$ ]] || [ "$current" != "$binding" ] ||
      [ "$now" -lt "$sampled" ] || [ "$((now - sampled))" -ge 30 ]; then
      # A native receiver delivers these rows when the turn ends, and a drain
      # there only reports them pending, so it gets no drain reminder.
      if [ "$(fm_wake_main_pending_reminder "$STATE/.main-eligible-rows")" = 1 ] &&
        ! fm_wake_drain_uses_hook main; then
        fm_primary_wake_record "$notice" "$now" "$binding" || :
      else
        rm -f -- "$notice"
      fi
    fi
  fi
  [ -f "$FM_HOME/config/relay-lite.json" ] || return 0
  fm_primary_relay_tick "$now" "$owner" "$identity"
}

fm_primary_relay_tick() {  # <now> <owner> <identity>
  local now=$1 owner=$2 identity=$3 input="$STATE/.primary-relay-input"
  local stamp="$STATE/.relay-midturn-check" due="$STATE/.primary-relay-reminder"
  local binding session="$owner"$'\t'"$identity" last='' prior='' payload='' started='' record=''
  local every=${FM_RELAY_MIDTURN_SECS:-120}
  case "$every" in ''|*[!0-9]*) every=120 ;; esac
  [ -s "$input" ] && IFS=$'\t' read -r started prior last payload < "$input" &&
    [ "$prior" = "$owner" ] && [ "$last" = "$identity" ] || return 0
  binding=$started$'\t'$owner$'\t'$identity
  if [ -s "$due" ] && [ ! "$input" -nt "$due" ] &&
    IFS= read -r record < "$due" && [ "$record" = "$binding" ]; then return 0; fi
  # Native Stop covers short turns. Measure a continuing session at most
  # once per interval, including when it accepts a fresh prompt.
  [[ "$started" =~ ^[0-9]+$ ]] || return 0
  if [ "$now" -ge "$started" ] && [ "$((now - started))" -lt "$every" ]; then return 0; fi
  last='' prior=''
  if [ -s "$stamp" ]; then IFS=$'\t' read -r last prior < "$stamp" || :; fi
  if [[ "$last" =~ ^[0-9]+$ ]] && [ "$prior" = "$session" ] &&
    [ "$now" -ge "$last" ] && [ "$((now - last))" -lt "$every" ]; then return 0; fi
  fm_primary_wake_record "$stamp" "$now" "$session" || return 0
  # The extension's JSON mode measures only. Its native Stop hook still owns
  # actual relay, and the generation check prevents publishing to a successor.
  (
    local checker result
    checker=${FM_RELAY_CHECK:-$(command -v relay-check 2>/dev/null || true)}
    checker=${checker:-${XDG_DATA_HOME:-$HOME/.local/share}/firstmate-extensions/runtime/context-relay-lite/relay-check}
    [ -f "$checker" ] && [ -x "$checker" ] || exit 0
    unset FM_TASK_ID
    # shellcheck source=bin/fm-timeout-lib.sh
    . "$SCRIPT_DIR/fm-timeout-lib.sh"
    result=$(fm_run_timed 30 "$checker" --json "$FM_HOME" <<< "$payload") || exit 0
    jq -e '.schema == "relay-lite.check.v1" and .role == "primary" and .state == "reached"' \
      <<< "$result" >/dev/null || exit 0
    [ "$(cat "$input" 2>/dev/null)" = "$binding"$'\t'"$payload" ] &&
      [ "$(cat "$STATE/.lock" 2>/dev/null)" = "$owner" ] &&
      [ "$(fm_pid_identity "$owner")" = "$identity" ] || exit 0
    fm_primary_wake_record "$due" "$binding"
  ) </dev/null >/dev/null 2>&1 &
}

fm_primary_continuity_owns() {  # <state> <session-identity>
  local current pid lock="$1/.watch-continuity.lock"
  [ -r "$lock/session-identity" ] && read -r current < "$lock/session-identity" &&
    [ "$current" = "$2" ] && read -r pid < "$lock/pid" && fm_pid_alive "$pid"
}

# A batch nobody has been woken for keeps its first detection. Every watcher
# cycle can add a row, and the next cycle checks delivery seconds after it
# starts, so restarting the grace on each new row starved the primary of
# every wake for as long as rows kept arriving.
fm_primary_wake_detected() {  # <epoch-sequence>
  local row='' detected='' now last_row last_result sent=''
  [ -r "$STATE/.primary-turn" ] && [ -n "$1" ] || return 0
  if [ -r "$STATE/.primary-wake-batch" ]; then read -r row detected < "$STATE/.primary-wake-batch" || :; fi
  [ "$row" != "$1" ] || return 0
  fm_epoch_seconds_to now
  if fm_primary_wake_row_valid "$row" && [[ "$detected" =~ ^[0-9]+$ ]]; then
    if [ -r "$STATE/.primary-wake-attempt" ] &&
      IFS=$'\t' read -r last_row _ last_result sent < "$STATE/.primary-wake-attempt"; then
      if [ "$last_result" = attempted ] || [ "$last_result" = native ]; then sent=$last_row; fi
    fi
    fm_primary_wake_row_covered "$row" "$sent" || now=$detected
  fi
  fm_primary_wake_record "$STATE/.primary-wake-batch" "$1" "$now"
}

fm_primary_wake_row_valid() { [[ "$1" =~ ^[1-9][0-9]*-[1-9][0-9]*$ ]]; }

fm_primary_wake_row_covered() {  # <row> <high-water row>
  fm_primary_wake_row_valid "$1" && fm_primary_wake_row_valid "$2" || return 1
  [ "${1%-*}" -lt "${2%-*}" ] ||
    { [ "${1%-*}" -eq "${2%-*}" ] && [ "${1#*-}" -le "${2#*-}" ]; }
}

fm_primary_wake_claude_claimed() {  # <session-pid> <detected-at>
  local rewake_at
  fm_autoarm_claim_open "$STATE" ||
    { fm_autoarm_ledger_read "$STATE" && [ "$FM_AUTOARM_OUTCOME" = rewake ] &&
      [ "$FM_AUTOARM_SESSION" = "$1" ] &&
      rewake_at=$(fm_path_mtime "$STATE/.claude-autoarm-epoch") &&
      [ "$rewake_at" -ge "$2" ]; }
}

fm_primary_wake_tick() {
  local row detected phase stopped owner identity now current target backend verdict
  local last_row last_identity last_result sent='' autoarm_lock="$STATE/.claude-autoarm.lock"
  local prompt=': Firstmate wake. Run bin/fm-wake-drain.sh, handle the full batch, then acknowledge it as directed.'
  [ -s "$FM_WAKE_QUEUE" ] && [ -r "$STATE/.primary-wake-batch" ] && [ -r "$STATE/.primary-turn" ] || return 0
  [ ! -e "$STATE/.afk" ] || return 0
  read -r row detected < "$STATE/.primary-wake-batch" || return 0
  IFS=$'\t' read -r phase stopped owner identity < "$STATE/.primary-turn" || return 0
  case "$detected:$stopped" in *[!0-9:]*|:*|*:) return 0 ;; esac
  case "$phase" in
    idle|failed) ;;
    active) fm_primary_turn_backstop "$stopped" "$owner" "$identity"; return 0 ;;
    *) return 0 ;;
  esac
  if [ -r "$STATE/.primary-wake-attempt" ] &&
    IFS=$'\t' read -r last_row last_identity last_result sent < "$STATE/.primary-wake-attempt"; then
    if [ "$last_identity" != "$identity" ]; then sent=''
    elif [ "$last_result" = attempted ] || [ "$last_result" = native ]; then sent=$last_row; fi
    fm_primary_wake_row_covered "$row" "$sent" && return 0
  fi
  fm_epoch_seconds_to now
  # Leave time for a native Stop to take ownership, and for its delivery to enter a turn.
  [ "$((now - stopped))" -ge 10 ] && [ "$((now - detected))" -ge 10 ] || return 0
  [ "$now" -ge "${FM_PRIMARY_WAKE_PROBE_AFTER:-0}" ] || return 0
  FM_PRIMARY_WAKE_PROBE_AFTER=$((now + 10))
  fm_afk_contract_away_present "$STATE" && return 0
  fm_primary_continuity_owns "$STATE" "$identity" || return 0
  fm_primary_wake_claude_claimed "$owner" "$detected" && return 0
  if [ -r "$STATE/.codex-native.lock/pid" ] && read -r current < "$STATE/.codex-native.lock/pid" &&
    fm_pid_alive "$current"; then return 0; fi
  main_has_eligible_queued_row latest "$row" || return 0
  row=$FM_PRIMARY_WAKE_ROW
  fm_primary_wake_row_covered "$row" "$sent" && return 0
  # A presented row from this detection already has a reader, even if it has yet to ACK.
  if [ -r "$FM_WAKE_PRESENTED_FILE" ] &&
    awk -v row="$row" -v since="$detected" '$1 == row && $2 >= since {found=1} END {exit !found}' "$FM_WAKE_PRESENTED_FILE"; then
    return 0
  fi
  target=$("$SCRIPT_DIR/fm-overseer-primary.sh" --locate "$owner" 2>/dev/null) || return 0
  backend=${target%% *}; target=${target#* }
  if [[ $("$SCRIPT_DIR/fm-harness.sh" ancestry "$owner" 2>/dev/null) == *' codex' ]]; then
    # The Codex session-start protocol already owns drain, ACK, quiet
    # handling and tool timing. This line remains visible in the conversation.
    prompt=': Firstmate wake.'
  fi
  [ "$(fm_backend_busy_state "$backend" "$target" 2>/dev/null)" != busy ] || return 0
  verdict=$(fm_backend_composer_state "$backend" "$target" 2>/dev/null) || return 0
  case "$verdict" in
    empty) ;;
    pending)
      if [ "${last_result:-}" != attempted ] || [ -z "$sent" ] ||
        ! fm_task_inbox_composer_holds "$backend" "$target" "$prompt"; then
        fm_primary_wake_record "$STATE/.primary-wake-attempt" "$row" "$identity" blocked-draft "$sent" || :
        return 0
      fi ;;
    *) return 0 ;;
  esac
  # Revalidate the exact hook record and lock at the last delivery boundary.
  [ "$(cat "$STATE/.primary-turn" 2>/dev/null)" = "$phase"$'\t'"$stopped"$'\t'"$owner"$'\t'"$identity" ] &&
    read -r current < "$STATE/.lock" && [ "$current" = "$owner" ] &&
    [ "$(fm_pid_identity "$owner")" = "$identity" ] &&
    [ ! -e "$STATE/.afk" ] && ! fm_afk_contract_away_present "$STATE" || return 0
  # The reserve may have lapsed during endpoint lookup. Revalidate the row
  # before claiming the input, just as the native Stop owner rechecks its batch.
  if [ -f "$STATE/.codex-weekly-quota" ]; then main_has_eligible_queued_row exact "$row" || return 0; fi
  # An ambiguous submit cannot justify a second automatic attempt of this row.
  fm_lock_try_acquire "$autoarm_lock" || return 0
  if fm_primary_wake_claude_claimed "$owner" "$detected" ||
    ! fm_primary_wake_record "$STATE/.primary-wake-attempt" "$row" "$identity" attempted; then
    fm_lock_release "$autoarm_lock"
    return 0
  fi
  fm_lock_release "$autoarm_lock"
  if [ "$verdict" = pending ]; then
    fm_backend_send_key "$backend" "$target" Enter >/dev/null 2>&1 || :
    return 0
  fi
  if verdict=$(FM_SEND_REQUIRE_EMPTY=1 fm_backend_send_text_submit "$backend" "$target" "$prompt" 1 0.4 0.3 2>/dev/null); then
    [ "$verdict" = send-failed ] || return 0
  fi
  # Clear only this known-undelivered attempt, preserving a newer native claim.
  if fm_lock_acquire_wait "$autoarm_lock"; then
    if [ "$(cat "$STATE/.primary-wake-attempt" 2>/dev/null)" = "$row"$'\t'"$identity"$'\t'attempted ]; then
      fm_primary_wake_record "$STATE/.primary-wake-attempt" "$row" "$identity" blocked-draft "$sent" || :
    fi
    fm_lock_release "$autoarm_lock"
  fi
}

fm_primary_wake_native_batch() {  # <row> <check|record>
  local row=$1 attempt identity result sent owner current
  fm_primary_wake_row_valid "$row" &&
    read -r owner < "$STATE/.lock" && current=$(fm_pid_identity "$owner") &&
    fm_primary_continuity_owns "$STATE" "$current" || return 1
  if [ -s "$STATE/.primary-wake-attempt" ] &&
    IFS=$'\t' read -r attempt identity result sent < "$STATE/.primary-wake-attempt" &&
    [ "$current" = "$identity" ]; then
    if [ "$result" = attempted ] || [ "$result" = native ]; then sent=$attempt; fi
    fm_primary_wake_row_covered "$row" "$sent" && return 0
  fi
  [ "$2" = record ] && fm_primary_wake_record "$STATE/.primary-wake-attempt" "$row" "$current" native
}
