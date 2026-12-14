#!/usr/bin/env bash
# fm-fleet-ledger.sh - append records to the opt-in fleet activity ledger.
#
# docs/fleet-ledger.md owns the public record contract (file, events, fields,
# limits). This header owns only the writer mechanics.
#
# Off by default. Every producer guards its call with one file test on the
# home's config/fleet-ledger flag, so while the flag is absent this script is
# never run. It repeats that test so a direct invocation writes nothing.
#
# Producers:
#   bin/fm-brief.sh              appended (in every worker's status command,
#                                right after its unchanged plain append)
#   bin/fm-spawn.sh              dispatched (fresh spawns), entity (deferral)
#   bin/fm-watch.sh              capture, entity (cleared deferral)
#   bin/fm-pr-check.sh           pr_ready (a PR registered for review, not the
#                                merge-time re-record from bin/fm-pr-merge.sh)
#   bin/fm-merge-outcome-lib.sh  merged ... pr (a recorded PR merge)
#   bin/fm-merge-local.sh        merged ... local (a local-only landing)
#   bin/fm-teardown.sh           cleaned_up
#   bin/fm-captain-hold.sh       entity (call opened/resolved)
#   bin/fm_delivery.py           entity (task, presentation, completion, application)
#   bin/fm_work.py               entity (structure, controls, outcome review)
#   bin/fm-busy-event.sh         entity (accepted activity and retirement)
#   bin/fm-worker-processes.py  stages liveness for capture
#   bin/fm-host-mirror.sh        entity (complete primary final)
#   status-writing owners       appended (permission, relay, spawn, primary closes)
#
# Usage:
#   fm-fleet-ledger.sh dispatched <task> <kind> <project> <harness> <model>
#   fm-fleet-ledger.sh pr_ready <task> <url>
#   fm-fleet-ledger.sh merged <task> pr <url>
#   fm-fleet-ledger.sh merged <task> local
#   fm-fleet-ledger.sh cleaned_up <task>
#   fm-fleet-ledger.sh capture [--poll]
#   fm-fleet-ledger.sh appended <config> <state>/<task>.status [--without-observation]
#   fm-fleet-ledger.sh entity <event> <task>
#   fm-fleet-ledger.sh entity-batch
#   fm-fleet-ledger.sh configuration
# configuration publishes resulting lane/project capacity and registry text after
# an operator edit; it never scans endpoints or snapshots work.
# docs/fleet-ledger.md owns entity event names and values.
# entity reads one JSON object from stdin, preserving its complete value.
# Entity returns failure; docs/fleet-ledger.md owns caller recovery policies.
# entity-batch reads ordered [event, task, value] triples from the work journal,
# appends under one try-lock, and exits 75 on contention so the drainer retries.
#
# capture appends one task.status record for every complete (newline-ended)
# line added to a state/<task>.status log since that task's byte offset in
# state/.<task>.fleet-ledger-offset. An absent offset reads from byte 0, and a
# log shorter than its offset is re-read from byte 0. A partial last line waits
# for a later capture. Records are appended before the offset is saved, so an
# interrupted capture repeats records rather than losing them. Without any
# grown log, capture returns after one size listing and sources nothing.
# Each captured line carries the existing canonical reporting-prefix fingerprint;
# display truncation and capture time never determine checkpoint coverage.
# appended captures only that task, so a worker's status line is recorded as
# soon as the worker writes it; the byte offset keeps the per-poll capture from
# recording it again. Its arguments name the home, because a worker has no
# firstmate environment: the flag lives in <config> and the state directory is
# the status file's directory.
# Remote imports use --without-observation to record the replicated status
# without tying the relay's cursor advancement to a local fleet snapshot.
# pr_ready, merged, and cleaned_up first capture their own task, so its status
# records precede them. cleaned_up then deletes the task's offset, because teardown
# retires that status log right after. dispatched deletes any leftover offset
# so a reused task id starts at byte 0 of its fresh log.
# Every write holds state/.fleet-ledger.lock, and the hourly compaction that
# docs/fleet-ledger.md describes runs at the end of a write under that lock.
# entity and appended never wait for that lock: their producers are hooks,
# busy-state writers holding their own lock, and workers' status commands. On
# contention entity leaves its finished record, and appended a capture request
# carrying its observation, in state/.fleet-ledger-spool/; every writer drains
# that spool in name order under the lock before its own record, and
# capture --poll runs while the spool is not empty.
#
# Environment: FM_HOME, FM_STATE_OVERRIDE, and FM_CONFIG_OVERRIDE resolve the
# home exactly as the other bin/ scripts do.
#
# Exit status: 0 on success or when off, 2 on a usage error, 1 when a record
# could not be written. Legacy producers ignore failure; entity reports it to its caller.
# Capture --poll defers a contended pass to the next watcher cycle.
# A complete capture pass leaves state/.fleet-ledger-captured with the mtime of
# its start, so a status log, spool entry, or liveness file not older than it
# may hold work that pass did not see. bin/fm-watch.sh starts capture --poll only
# then, instead of on every cycle; a contended or failed pass leaves the record
# unchanged, so the next cycle retries it.
set -u
# Byte semantics for offsets and lengths; jq still reads the text as UTF-8.
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
LEDGER="$STATE/fleet-ledger.jsonl"
LOCK="$STATE/.fleet-ledger.lock"
TEXT_MAX_CHARS=2000
spool_dir() { printf '%s/.fleet-ledger-spool' "$STATE"; }
ENTITY_EVENTS='^(call\.(opened|resolved|application)|task\.(presentation|changed|completion|review|usage|dispatch_wait)|work\.(structure|control|aliases)|agent\.(activity|retired|liveness)|primary\.final)$'

usage() {
  echo "usage: fm-fleet-ledger.sh dispatched <task> <kind> <project> <harness> <model> | pr_ready <task> <url> | merged <task> pr <url> | merged <task> local | cleaned_up <task> | capture [--poll] | configuration | appended <config> <state>/<task>.status [--without-observation] | entity <event> <task> (JSON object on stdin) | entity-batch (JSON array on stdin)" >&2
  exit 2
}

task_ok() {
  case "$1" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac
}

cmd=${1:-}
case "$cmd" in
  entity)
    { [ "$#" -eq 3 ] && task_ok "$3"; } || usage
    [[ "$2" =~ $ENTITY_EVENTS ]] || usage
    ;;
  entity-batch) [ "$#" -eq 1 ] || usage ;;
  dispatched) { [ "$#" -eq 6 ] && task_ok "$2"; } || usage ;;
  pr_ready) { [ "$#" -eq 3 ] && task_ok "$2" && [ -n "$3" ]; } || usage ;;
  merged)
    task_ok "${2:-}" || usage
    case "$#:${3:-}" in 4:pr) [ -n "$4" ] || usage ;; 3:local) ;; *) usage ;; esac
    ;;
  cleaned_up) { [ "$#" -eq 2 ] && task_ok "$2"; } || usage ;;
  capture) case "$#:${2:-}" in 1:|2:--poll) ;; *) usage ;; esac ;;
  configuration) [ "$#" -eq 1 ] || usage ;;
  appended)
    case "$#:${4:-}" in 3:|4:--without-observation) ;; *) usage ;; esac
    [ -n "$2" ] || usage
    case "$3" in /*/*.status) ;; *) usage ;; esac
    APPENDED_TASK=${3##*/}
    APPENDED_TASK=${APPENDED_TASK%.status}
    task_ok "$APPENDED_TASK" || usage
    CONFIG=$2
    STATE=${3%/*}
    LEDGER="$STATE/fleet-ledger.jsonl"
    LOCK="$STATE/.fleet-ledger.lock"
    ;;
  *) usage ;;
esac

[ -e "$CONFIG/fleet-ledger" ] || exit 0
[ -d "$STATE" ] && [ ! -L "$STATE" ] || exit 1

offset_path() { printf '%s/.%s.fleet-ledger-offset' "$STATE" "$1"; }

read_offset() { # <task> <out-var>: saved byte offset, 0 when absent or malformed
  local value=0
  { IFS= read -r value < "$STATE/.$1.fleet-ledger-offset"; } 2>/dev/null || value=0
  case "$value" in ''|*[!0-9]*) value=0 ;; esac
  printf -v "$2" '%s' "$value"
}

# Print "<task>\t<size>" for every status log whose size differs from its
# saved offset, using one wc call for the whole state directory.
grown_logs() {
  local -a logs=()
  local f size path id saved
  for f in "$STATE"/*.status; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    id=${f##*/}
    task_ok "${id%.status}" || continue
    logs+=("$f")
  done
  [ "${#logs[@]}" -gt 0 ] || return 0
  wc -c -- "${logs[@]}" 2>/dev/null | while read -r size path; do
    case "$path" in "$STATE"/*.status) ;; *) continue ;; esac
    id=${path##*/}
    id=${id%.status}
    read_offset "$id" saved
    [ "$size" = "$saved" ] || printf '%s\t%s\n' "$id" "$size"
  done
}

LIBS_LOADED=0
load_libs() {
  [ "$LIBS_LOADED" = 1 ] && return 0
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh" || return 1
  # shellcheck source=bin/fm-classify-lib.sh
  . "$SCRIPT_DIR/fm-classify-lib.sh" || return 1
  LIBS_LOADED=1
}

# append <event> <task> <JSON object on stdin>
# Every dynamic record value, including large snapshots, travels to jq on
# stdin; none is copied into an exec argument.
append() {
  local event=$1 task=$2 payload line
  payload=$(cat) || return 1
  line=$(printf '%s\0' "$event" "$task" "$FM_HOME" "$observation" "$payload" |
    jq -cRs '
      split("\u0000") as $fields |
      ($fields[3] | fromjson) as $observation |
      ($fields[4] | fromjson) as $extra |
      {v: 1, ts: (now | floor), event: $fields[0], task: $fields[1], home: $fields[2]} +
      $extra + (if $observation == null then {} else {observation: $observation} end)') \
    || return 1
  printf '%s\n' "$line" >> "$LEDGER"
}

# The status-line grammar belongs to bin/fm-classify-lib.sh; this only projects it.
append_status() { # <task> <status-line> <canonical-prefix-token> [<wait-until-epoch-or-null>]
  local task=$1 line=$2 token=$3 verb key text declared_at payload
  status_line_verb "$line" verb
  case "$verb" in [a-z]*) case "$verb" in *[!a-z-]*) verb='' ;; esac ;; *) verb='' ;; esac
  key=$(_fm_decision_key "$line" 2>/dev/null) || key=''
  [ "$key" != default ] || key=''
  text=${line#*:}
  declared_at=$(status_line_at_epoch "$line") || declared_at=null
  payload=$(printf '%s\0' "$verb" "$key" "$text" "$declared_at" "$token" "${4:-}" |
    jq -cRs --argjson max "$TEXT_MAX_CHARS" '
      split("\u0000") as $fields |
      def n: if . == "" then null else . end;
      {state: ($fields[0] | n), key: ($fields[1] | n), text: $fields[2][0:$max],
       declared_at: ($fields[3] | fromjson), status_token: $fields[4]} +
      (if $fields[5] == "" then {} else
         {wait_until: ($fields[5] | fromjson | if . == null then null else todate end)} end)') || return 1
  printf '%s\n' "$payload" | append task.status "$task"
}

capture_task() { # <task>; caller holds the lock
  local task=$1 log offset data complete tail line saved boundaries entry token declaration wait_until='' final resolve legacy_re
  log="$STATE/$task.status"
  saved=$(offset_path "$task")
  [ -f "$log" ] && [ ! -L "$log" ] || return 0
  read_offset "$task" offset
  data=$(wc -c < "$log") || return 1
  data=${data//[[:space:]]/}
  [ "$data" -ge "$offset" ] || offset=0
  [ "$data" -gt "$offset" ] || return 0
  # The trailing x keeps a final newline that command substitution would strip.
  data=$(tail -c "+$((offset + 1))" "$log"; printf x) || return 1
  data=${data%x}
  tail=${data##*$'\n'}
  complete=${data%"$tail"}
  [ -n "$complete" ] || return 0
  # Preserve exact canonical source lines, including text beyond the display cap.
  # The existing byte offset selects the suffix; tokens identify reporting prefixes.
  boundaries=$(python3 - "$SCRIPT_DIR" "$log" "$offset" "${#complete}" <<'PY'
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
from fm_progress import status_boundaries
offset, length = int(sys.argv[3]), int(sys.argv[4])
with Path(sys.argv[2]).open('rb') as stream:
    source = stream.read(offset + length).decode('utf-8')
position = 0
previous = None
for raw, (line, token) in zip(source.splitlines(keepends=True), status_boundaries(source)):
    position += len(raw.encode('utf-8'))
    if position > offset and line.strip():
        if previous is not None:
            print('0\t' + previous)
        previous = token + '\t' + line
if previous is not None:
    print('1\t' + previous)
PY
) || return 1
  offset=$((offset + ${#complete}))
  if [ -n "$boundaries" ] && { [ "$task_wait_observation" = 1 ] || { [ "$cmd" = capture ] && [ "$(_fm_status_kind "$log")" = secondmate ]; }; }; then
    # Give the last event in the batch the wait declared by the same complete
    # prefix, including keyed resolutions. This keeps the fleet read optional.
    resolve=${FM_CLASSIFY_RESOLVE_VERB:-$FM_CLASSIFY_RESOLVE_VERB_DEFAULT}
    legacy_re="^[[:space:]]*(${FM_CAPTAIN_RE:-$FM_CLASSIFY_CAPTAIN_RE_DEFAULT})"
    if ! declaration=$(head -c "$offset" "$log" | tail -n "$FM_CLASSIFY_EVENT_WINDOW_LINES" |
      _fm_status_declared_wait_scan "$resolve" "$legacy_re"); then
      declaration=$(head -c "$offset" "$log" | _fm_status_declared_wait_scan "$resolve" "$legacy_re") || declaration=''
    fi
    wait_until=$(status_paused_until "$declaration") || wait_until=null
  fi
  while IFS= read -r entry; do
    final=${entry%%$'\t'*}
    entry=${entry#*$'\t'}
    token=${entry%%$'\t'*}
    line=${entry#*$'\t'}
    [ -n "${line//[[:space:]]/}" ] || continue
    if [ "$final" = 1 ]; then
      append_status "$task" "$line" "$token" "$wait_until" || return 1
    else
      append_status "$task" "$line" "$token" || return 1
    fi
  done <<< "$boundaries"
  printf '%s\n' "$offset" > "$saved.tmp" && mv -f "$saved.tmp" "$saved"
}

CAPTURE_MARK="$STATE/.fleet-ledger-captured"
CAPTURE_MARK_TMP=
if [ "$cmd" = capture ]; then
  # Stamped before anything is read, so a write during this pass stays newer.
  CAPTURE_MARK_TMP="$CAPTURE_MARK.$$"
  trap 'rm -f -- "$CAPTURE_MARK_TMP"' EXIT
  : > "$CAPTURE_MARK_TMP" 2>/dev/null || CAPTURE_MARK_TMP=
  grown=$(grown_logs) || exit 1
  if [ -z "$grown" ] && ! compgen -G "$STATE/.fleet-liveness/*.json" >/dev/null &&
    ! compgen -G "$(spool_dir)/*" >/dev/null; then
    [ -z "$CAPTURE_MARK_TMP" ] || mv -f -- "$CAPTURE_MARK_TMP" "$CAPTURE_MARK" 2>/dev/null || true
    exit 0
  fi
fi

# A fleet observation costs hundreds of processes and, under load, about a
# minute, and every status append waited for a fresh one. An append within
# FM_FLEET_OBSERVATION_REUSE_SECS (default 300) of the last observation reuses
# it. An older one is still recorded while a single refresh runs beside the
# caller, so only the first observation of a home is ever waited for. A zero
# window samples every append in the foreground.
fleet_observation_mtime() {  # <file>
  if [ "$(uname -s)" = Darwin ]; then /usr/bin/stat -f %m "$1" 2>/dev/null; else stat -c %Y "$1" 2>/dev/null; fi
}
fleet_observation_refresh() {  # <cache> <lock> <reuse>
  local value
  value=$(FM_HOME="$FM_HOME" bash "$SCRIPT_DIR/fm-fleet-snapshot.sh" --work-observation </dev/null 2>/dev/null | jq -ce 'select(type == "object")') || value=
  if [ -n "$value" ] && [ "$3" -gt 0 ]; then
    if ! { printf '%s\n' "$value" > "$1.$$" && mv -f "$1.$$" "$1"; }; then rm -f "$1.$$"; fi
  fi
  rmdir "$2" 2>/dev/null || :
  [ -z "$value" ] || printf '%s\n' "$value"
}
fleet_work_observation() {
  local cache="$STATE/.fleet-work-observation.json" lock="$STATE/.fleet-work-observation.lock"
  local reuse=${FM_FLEET_OBSERVATION_REUSE_SECS:-300} now mtime
  [[ "$reuse" =~ ^[0-9]+$ ]] || reuse=300
  now=$(date +%s)
  if [ "$reuse" -gt 0 ] && [ -f "$cache" ] && mtime=$(fleet_observation_mtime "$cache") &&
    [ "$mtime" -le "$now" ] && [ $((now - mtime)) -lt "$reuse" ]; then
    printf '%s\n' "$(< "$cache")"
    return 0
  fi
  if ! mkdir "$lock" 2>/dev/null; then
    if mtime=$(fleet_observation_mtime "$lock") && [ $((now - mtime)) -gt 300 ]; then
      rmdir "$lock" 2>/dev/null || :
    fi
    [ "$reuse" -gt 0 ] && [ -f "$cache" ] && printf '%s\n' "$(< "$cache")"
    return 0
  fi
  if [ "$reuse" -gt 0 ] && [ -f "$cache" ]; then
    ( fleet_observation_refresh "$cache" "$lock" "$reuse" >/dev/null ) </dev/null >/dev/null 2>&1 &
    printf '%s\n' "$(< "$cache")"
    return 0
  fi
  fleet_observation_refresh "$cache" "$lock" "$reuse"
}

# Sample status and dispatch before the ledger lock, using Bearings' local facts.
# Entity producers can hold the shared work lock; publish their supplied value
# without a fleet snapshot that would block unrelated card/backlog mutations.
# A failed observation never prevents the underlying event from being recorded.
observation=null
task_wait_observation=0
# Consume producer-controlled input before taking the shared lock. A producer
# can pause or disappear mid-stream, and must not block unrelated publications.
if [ "$cmd" = entity ]; then
  entity_line=$(jq -cse --arg event "$2" --arg task "$3" --arg home "$FM_HOME" '
    if length == 1 and (.[0] | type) == "object" then
      {event: $event, task: $task, home: $home, value: .[0]}
    else error("expected one object") end') || exit 1
fi
if [ "$cmd" = entity-batch ]; then
  entity_lines=$(jq -cse --arg events "$ENTITY_EVENTS" --arg home "$FM_HOME" '
    def valid:
      type == "array" and length == 3 and
      (.[0] | type == "string" and test($events)) and
      (.[1] | type == "string" and test("^[A-Za-z0-9_-][A-Za-z0-9._-]*$")) and
      (.[2] | type == "object");
    if length == 1 and (.[0] | type == "array" and length > 0 and all(.[]; valid)) then
      (now | floor) as $ts | .[0][] |
      {v: 1, ts: $ts, event: .[0], task: .[1], home: $home, value: .[2]}
    else error("expected work journal event triples") end') || exit 1
fi
case "$cmd:${4:-}" in
  appended:--without-observation) task_wait_observation=1 ;;
  appended:*|dispatched:*)
    observation=$(fleet_work_observation) || observation=null
    [ -n "$observation" ] || observation=null
    ;;
esac

# Leave this record for the lock holder instead of waiting for the lock.
spool_record() {
  local dir name tmp
  dir=$(spool_dir)
  mkdir -p "$dir" 2>/dev/null && [ -d "$dir" ] && [ ! -L "$dir" ] || return 1
  name="$(date +%s).$$.$RANDOM"
  tmp="$dir/.$name.tmp"
  case "$cmd" in
    entity)
      printf '{"v":1,"ts":%s,%s\n' "${name%%.*}" "${entity_line#\{}" > "$tmp" &&
        mv -f "$tmp" "$dir/$name.entity" ;;
    appended)
      printf '%s\n%s\n%s\n' "$APPENDED_TASK" "$task_wait_observation" "$observation" > "$tmp" &&
        mv -f "$tmp" "$dir/$name.capture" ;;
    *) false ;;
  esac || { rm -f -- "$tmp"; return 1; }
}

# Under the lock: append spooled records in name order, before this writer's own.
drain_spool() {
  local dir f task wait_flag value own_observation=$observation own_wait=$task_wait_observation rc=0
  dir=$(spool_dir)
  [ -d "$dir" ] && [ ! -L "$dir" ] || return 0
  for f in "$dir"/*; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    case "$f" in
      *.entity)
        if cat -- "$f" >> "$LEDGER"; then rm -f -- "$f"; else rc=1; fi
        ;;
      *.capture)
        task='' wait_flag='' value=''
        { IFS= read -r task; IFS= read -r wait_flag; IFS= read -r value; } < "$f"
        if ! task_ok "$task"; then rm -f -- "$f"; continue; fi
        observation=${value:-null}
        task_wait_observation=${wait_flag:-0}
        if capture_task "$task"; then rm -f -- "$f"; else rc=1; fi
        ;;
    esac
  done
  observation=$own_observation
  task_wait_observation=$own_wait
  return "$rc"
}

load_libs || exit 1
if [ "$cmd" = entity-batch ]; then
  fm_lock_try_acquire "$LOCK" || exit 75
elif [ "$cmd" = capture ] && [ "${2:-}" = --poll ]; then
  # The next poll retries a contended capture. Leave the watcher beacon free.
  fm_lock_try_acquire "$LOCK" || exit 0
elif [ "$cmd" = entity ] || [ "$cmd" = appended ]; then
  if ! fm_lock_try_acquire "$LOCK"; then
    spool_record && exit 0
    fm_lock_acquire_wait "$LOCK" || exit 1
  fi
else
  fm_lock_acquire_wait "$LOCK" || exit 1
fi
trap 'fm_lock_release "$LOCK"; [ -z "$CAPTURE_MARK_TMP" ] || rm -f -- "$CAPTURE_MARK_TMP"' EXIT
rc=0
drain_spool || rc=1
drained_liveness=0
case "$cmd" in
  capture|cleaned_up)
    if compgen -G "$STATE/.fleet-liveness/*.json" >/dev/null; then
      python3 -I "$SCRIPT_DIR/fm_fleet_liveness.py" "$STATE/.fleet-liveness" "$LEDGER" "$FM_HOME" || exit 1
      drained_liveness=1
    fi ;;
esac
# shellcheck disable=SC2016 # $names below are jq variables, not shell ones.
case "$cmd" in
  configuration)
    value=$(python3 - "$CONFIG" "$FM_HOME/data/projects.md" <<'PYCONFIG'
import json, pathlib, sys
config = pathlib.Path(sys.argv[1])
paths = dict(lane_capacity=config/'lane-capacity', project_capacity=config/'project-capacity', projects=pathlib.Path(sys.argv[2]))
print(json.dumps({k:p.read_text() if p.exists() else None for k,p in paths.items()}))
PYCONFIG
    ) || exit 1
    payload=$(printf '%s' "$value" | jq -c '{value: .}') || exit 1
    printf '%s\n' "$payload" | append home.configuration home || rc=1
    ;;
  entity)
    entity_ts=$(date +%s) || exit 1
    printf '{"v":1,"ts":%s,%s\n' "$entity_ts" "${entity_line#\{}" >> "$LEDGER" || rc=1
    ;;
  entity-batch)
    printf '%s\n' "$entity_lines" >> "$LEDGER" || rc=1
    ;;
  capture)
    while IFS=$'\t' read -r task _; do
      capture_task "$task" || rc=1
    done <<< "$grown"
    ;;
  appended)
    capture_task "$APPENDED_TASK" || rc=1
    ;;
  dispatched)
    rm -f -- "$(offset_path "$2")"
    payload=$(printf '%s\0' "$3" "$4" "$5" "$6" | jq -cRs '
      split("\u0000") as $fields |
      def n: if . == "" then null else . end;
      {kind: ($fields[0] | n), project: ($fields[1] | n), harness: ($fields[2] | n), model: ($fields[3] | n)}') || exit 1
    printf '%s\n' "$payload" | append task.dispatched "$2" || rc=1
    ;;
  pr_ready)
    capture_task "$2" || rc=1
    payload=$(printf '%s' "$3" | jq -Rsc '{pr: .}') || exit 1
    printf '%s\n' "$payload" | append task.pr_ready "$2" || rc=1
    ;;
  merged)
    capture_task "$2" || rc=1
    if [ "$3" = pr ]; then
      payload=$(printf '%s' "$4" | jq -Rsc '{via: "pr", pr: .}') || exit 1
      printf '%s\n' "$payload" | append task.merged "$2" || rc=1
    else
      printf '%s\n' '{"via":"local"}' | append task.merged "$2" || rc=1
    fi
    ;;
  cleaned_up)
    capture_task "$2" || rc=1
    printf '{}\n' | append task.cleaned_up "$2" || rc=1
    [ "$rc" -ne 0 ] || rm -f -- "$(offset_path "$2")"
    ;;
esac
# Hourly compaction; state/.fleet-ledger.compacted's mtime is the last one.
if [ "$drained_liveness" = 0 ] && [ -s "$LEDGER" ] &&
  ! compgen -G "$STATE/.fleet-liveness/*.json" >/dev/null &&
  [ -z "$(find "$STATE/.fleet-ledger.compacted" -mmin -60 2>/dev/null)" ]; then
  python3 - "$LEDGER" "$STATE/.fleet-ledger.compacted" "$FM_HOME" <<'PYCOMPACT' || echo "fm-fleet-ledger: could not compact $LEDGER; the next write retries" >&2
import json, os, sys
ledger, stamp, owner = sys.argv[1:]
latest, cleaned, verified_cleanup = {}, {}, {}
with open(ledger, 'rb') as stream:
    for index, line in enumerate(stream):
        try:
            record = json.loads(line)
        except ValueError:
            continue  # unreadable, so no reader could use it either
        if not line.endswith(b'\n') or not isinstance(record, dict):
            continue
        home, task, event = record.get('home'), record.get('task'), record.get('event')
        if event == 'agent.liveness' and record.get('superseded'):
            continue
        latest[home, task, event] = index, line
        if event == 'task.cleaned_up':
            cleaned[home, task] = index
            # Legacy rows with no home belong to this ledger's owner.
            cleanup_home = record.get('home', owner)
            version, timestamp = record.get('v'), record.get('ts')
            if isinstance(cleanup_home, str) and cleanup_home and isinstance(task, str) and task:
                valid = type(version) is int and version == 1 and type(timestamp) is int and timestamp >= 0
                verified_cleanup[cleanup_home, task] = index if valid else -1
kept = []
for (home, task, event), (index, line) in latest.items():
    if event == 'task.dispatched':
        record = json.loads(line)
        # Append order distinguishes a later cleanup from an older incarnation.
        if index < verified_cleanup.get((record.get('home', owner), task), -1) and 'observation' in record:
            del record['observation']
            line = (json.dumps(record, ensure_ascii=False, separators=(',', ':')) + '\n').encode('utf-8', 'backslashreplace')
    elif index < cleaned.get((home, task), -1):
        continue
    kept.append((index, line))
kept.sort()
temporary = ledger + '.compact'
with open(temporary, 'wb') as stream:
    stream.writelines(line for _, line in kept)
    stream.flush()
    os.fsync(stream.fileno())
os.chmod(temporary, os.stat(ledger).st_mode & 0o777)
os.replace(temporary, ledger)
open(stamp, 'a').close()
os.utime(stamp)
PYCOMPACT
fi
[ "$rc" -eq 0 ] || echo "fm-fleet-ledger: could not record $cmd${2:+ for $2}; the ledger may be missing records" >&2
if [ "$rc" -eq 0 ] && [ -n "$CAPTURE_MARK_TMP" ]; then
  mv -f -- "$CAPTURE_MARK_TMP" "$CAPTURE_MARK" 2>/dev/null || true
fi
exit "$rc"
