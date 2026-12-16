#!/usr/bin/env bash
# fm-capacity.sh - report open lanes and host headroom for queued-work dispatch,
# and publish this home's lane facts for placement.
#
# Usage:
#   fm-capacity.sh            the report: one key=value line, then a human summary
#   fm-capacity.sh --json     the fm-lane-capacity.v1 document on stdout
#   fm-capacity.sh --publish  write that document to state/lane-capacity.json
#   fm-capacity.sh --admit [--task-brief PATH]  this home's live admission verdict
#   fm-capacity.sh --admit-notice [--task-brief PATH]  with one load point of notice headroom
#   fm-capacity.sh --check-load-wait N  exit 0 if N is below an admission limit, 1 otherwise, 2 if unknown
#
# It reads this home's state/*.meta, the lane policy, optional local capacity
# limits, any named pressure files and reserve flags, and the host's probes.
# It never spawns, locks, or changes anything; --publish writes its one file.
# It is network-free unless config/lane-capacity names a quota-provider.
# docs/configuration.md "Lane capacity" owns both settings.
#
# Report: the first line is machine-readable, one space-separated key=value
# list in this fixed order:
#   capacity: free_lanes=<N|unknown> reason=<reason> lanes=<N> target=<N|none|invalid>
#     secondmates=<N> load1=<X|unknown> cores=<N|unknown>
#     mem_free_pct=<N|unknown> disk_free_mb=<N|unknown>
# (one physical line). A short human summary follows it. load1, cores,
# mem_free_pct and disk_free_mb are always this host's own probes.
# Project waits name the last pool refusal observed by the dispatcher,
# independently of the home admission verdict.
#
# lanes counts task metadata records whose kind is not secondmate (ship and
# scout work, including records not yet reconciled after an endpoint died).
# secondmates counts persistent secondmates separately; they hold no lane.
#
# target is the cap from config/lane-capacity, or none for an uncapped home.
# A malformed setting reports target=invalid reason=invalid-target, names
# the problem on stderr, and exits 1.
#
# With a target, free_lanes is at most target minus lanes (never below 0).
# Without a target, free_lanes is the number that fit in memory, or unknown
# when memory cannot be measured. A constraint sets free_lanes=0 and reason
# names the constraints, comma-separated:
#   cpu       configured 5-minute load per core threshold for heavy work;
#             or 1-minute load average at the policy limit per logical core
#             (an agent lane mostly waits on its model, so load alone only
#             stops launches when the host is truly saturated)
#   memory    probe basis: free-memory percentage < 10; or no lane fits in
#             memory (see Memory below)
#   disk      probe basis: free space on the filesystem holding FM_HOME
#             < 5120 MB; or a disk row under min-disk-gb
#   pressure  beat basis: the pressure level is warn or critical
#   load      load1 is at or over max-load1
#   settling  a worker started within the current load observation window
#   reserve   a reserve-flag file exists
#   pause     the general pause record state/.pause-general exists (bin/fm-pause.sh
#             owns it); it holds every new launch whatever the cap or config
#   battery   a fresh beat reports the machine on battery
#   machine   the machine's resource governor (bin/fm-governor.py) defers
#             another agent session under the usage profile
# With a usage profile other than off, the governor replaces the load,
# memory, settling and beat-pressure constraints: max-load1, the policy's
# per-core limits, max-load5-per-core, min-avail-gb and lane-footprint-gb are
# reported as superseded and not evaluated, the lane footprint is measured,
# and --check-load-wait compares against the governor's contention line.
# --admit with FM_GOVERNOR_OWNER set reserves the admitted launch's place in
# the governor's pool until that task's session registers.
# Otherwise reason is full at a configured cap and ok when admission is open.
#
# Memory. The lanes that fit are floor((available - reserve) / footprint),
# and free_lanes never exceeds them. available is the beat's avail_gb, else
# this host's probe. reserve is min-avail-gb, else max(1, 10% of total) GB.
# footprint is lane-footprint-gb when set; otherwise it is measured as the
# 75th percentile of the memory of each live lane's whole process tree
# (bin/fm-worker-processes.py footprint: proportional on Linux, so shared
# pages count once), never under 0.3 GB, and 0.5 GB
# while no lane can be measured. Unknown available memory evaluates nothing.
# On Darwin available memory is hw.memsize x kern.memorystatus_level / 100;
# its match to memory a lane can use is unmeasured on a real Mac.
#
# Pressure basis. Each pressure-file is a lookout.beat 1.x document judged by
# its own file age against its interval_s (default 15): live up to two
# intervals, late (used, with "beat N s old" in why) up to four, stale beyond
# that and skipped. A missing, unreadable, or foreign file is skipped with its
# reason in why. With any fresh file the basis is beat: the worst fresh level
# wins, the first fresh file supplies memory, run queue, load and swap, every
# fresh file's disk rows count, and any fresh on_battery true counts. With no
# fresh file the basis is probe, and the level is warn when a cpu, memory, or
# disk probe constraint holds, else ok; with no probe at all it is none and
# the level unknown. Reading beats needs jq; without jq every beat is skipped.
# A fresh beat missing load, memory, or disk rows leaves max-load1,
# min-avail-gb, and min-disk-gb judged on this host's own probes.
#
# Probes degrade gracefully: an unavailable probe prints unknown and its
# constraint is not evaluated. Darwin reads sysctl (vm.loadavg,
# kern.memorystatus_level, hw.logicalcpu, hw.memsize, kern.boottime); other
# systems read /proc/loadavg, /proc/meminfo (MemAvailable/MemTotal),
# /proc/uptime, /proc/stat btime and /proc/sys/kernel/random/boot_id; cores
# come from getconf with a sysctl fallback; disk comes from df -Pk.
#
# --json prints one fm-lane-capacity.v1 object (needs jq):
#   schema, generated_epoch (this host's clock), home ("main", or the id in
#   .fm-secondmate-home), machine (the first readable beat's host, else the
#   short host name),
#   lanes {count, pr_ready (records with a pr= line), ids}; agents proven dead
#   and fully parked workers with a confirmed missing endpoint release their lane;
#   uncertain identities and lifecycle operations retain it.
#   cap {target (number or null), status ok|none|invalid},
#   projects (clone directory names under projects/),
#   project_waits [{task, project (directory name), reason}],
#   pressure {level ok|warn|critical|unknown, why[], basis beat|probe|none,
#     beat_age_s, avail_gb, total_gb, runq_per_core (probe basis: load1 over
#     cores), swap_rate_pps_1m, mem_stall_pct, load1, on_battery,
#     disks[{label, free_gb}]},
#   uptime_s, boot_id, boots[] (boot epochs, last 10: the current boot is
#     appended when boot_id differs from the previously published document's),
#   watcher_beat_age_s (age of state/.last-watcher-beat, null when absent),
#   reserve {flag not-configured|absent|present, label},
#   captain not-configured|present|idle|away|unknown (captain-idle: away while
#     an away record exists, else macOS HID idle time under the threshold is
#     present and at or over it idle; anything unreadable is unknown),
#   quota null | {provider, runway} (the all_models runway status from
#     quota-axi --json --provider <p> --max-age 15m, bounded to 5 s; unknown
#     when it cannot be read),
#   limits {min_avail_gb, lane_footprint_gb, min_disk_gb, max_load1,
#     max_load1_per_core, max_load5_per_core} (null when unset),
#   memory {reserve_gb, lane_footprint_gb, footprint_basis configured|measured|
#     default, measured_lanes, lanes_fit} (the Memory rule's figures; null
#     when available memory is unknown),
#   test_slots {slots, occupied, waiting_runs}, with nulls when unobserved,
#   governor {profile, verdict (the governor's one-line session verdict, null
#     when off), superseded_limits[]},
#   verdict {admit, free_lanes, reasons[]}.
# verdict.admit is true when the policy permits admission, including with no
# cap and an unknown free-lane count. The document carries
# labels and derived states only, never paths, addresses, commands, or tokens:
# a beat's own why and error text is published as counts (pressure_why=N,
# beat_errors=N), and an invalid config line by its line number and a fixed
# reason. --json and --publish print the full detail on stderr.
#
# --publish writes the document atomically (mode 0600), skipping when
# state/lane-capacity.json is younger than
# FM_LANE_CAPACITY_PUBLISH_INTERVAL seconds (default 300; 0 always publishes).
# Nothing decides from the document (admission runs a live --admit), and one
# publication costs about a hundred processes, so the default is long.
# A malformed config is still published with cap.status invalid. It is
# best-effort: every failure goes to stderr and it exits 0.
#
# --admit exits 0 when the verdict admits and 75 with one `deferred:` line
# on stderr when it does not. A general pause defers even in an uncapped home.
# A task brief with an exact "Dispatch CPU: heavy" line selects the sustained
# load check. Existing briefs and the general lane report use model admission.
# --admit-notice uses the same verdict but requires load at least 1 below a
# one-minute load limit, reducing false retry wakes as load changes.
# Capped homes wait one minute after the last ship or scout launch.
# fm-spawn.sh updates state/.last-lane-launch under the home task-set lock.
#
# Environment: FM_HOME, FM_STATE_OVERRIDE, FM_CONFIG_OVERRIDE, and
# FM_PROJECTS_OVERRIDE resolve the home exactly as the other bin/ scripts do.
#
# Exit status: 0 on a report, 1 on an invalid config/lane-capacity (report,
# --json, --admit), 2 on a usage error or --json without jq, 75 on an --admit
# deferral.
set -u
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
PROJECTS="${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}"
LANE_CONFIG="$CONFIG/lane-capacity"
PUBLISHED="$STATE/lane-capacity.json"
adaptive=0
# shellcheck source=bin/fm-platform-lib.sh
. "$SCRIPT_DIR/fm-platform-lib.sh"
# A usage profile hands load, memory and settling to the machine's resource
# governor (bin/fm-governor.py); off keeps the hand-set thresholds below.
governor_profile=off
if [ "${FM_USAGE_PROFILE:-}" = off ]; then
  :
elif governor_profile=$(FM_HOME="$FM_HOME" FM_CONFIG_OVERRIDE="$CONFIG" python3 -B "$SCRIPT_DIR/fm-governor.py" profile); then
  governor_profile=${governor_profile%% *}
else
  echo "fm-capacity: usage profile unreadable; the hand-set lane thresholds decide" >&2
  governor_profile=off
fi
[ "$governor_profile" = off ] || adaptive=1

MEM_FREE_MIN_PCT=10
DISK_FREE_MIN_MB=5120
LANE_FOOTPRINT_DEFAULT_GB=0.5
LANE_FOOTPRINT_FLOOR_GB=0.3
QUOTA_TIMEOUT=5
BOOTS_KEPT=10
LANE_LOAD_SAMPLE_SECS=60

mode=report
notice=0
task_brief=
case "${1:-}" in
  -h|--help) sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
  "") ;;
  --json) mode=json ;;
  --publish) mode=publish ;;
  --admit) mode=admit ;;
  --admit-notice) mode=admit; notice=1 ;;
  --check-load-wait) mode=load_wait; [ "$#" = 2 ] || exit 2; wait_threshold=$2 ;;
  *) echo "usage: fm-capacity.sh [--json|--publish|--admit|--admit-notice|--help]" >&2; exit 2 ;;
esac
if [ "$mode" = admit ] && [ "$#" = 3 ] && [ "$2" = --task-brief ] && [ -n "$3" ]; then
  task_brief=$3
elif [ "$#" -gt 1 ] && [ "$mode" != load_wait ]; then
  echo "usage: fm-capacity.sh [--json|--publish|--admit|--admit-notice|--help]" >&2
  exit 2
fi

is_uint() {
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
}

is_num() {  # non-negative decimal
  case "$1" in ''|*[!0-9.]*|*.*.*|.*|*.) return 1 ;; esac
}

num_lt() { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a < b)}'; }

online_cores() {
  local count
  count=$(getconf _NPROCESSORS_ONLN 2>/dev/null) || count=
  if ! is_uint "$count" || [ "$count" -le 0 ]; then
    count=$(sysctl -n hw.logicalcpu 2>/dev/null) || return 1
  fi
  is_uint "$count" && [ "$count" -gt 0 ] && printf '%s\n' "$count"
}

file_mtime() {
  local m
  m=$(stat -c %Y "$1" 2>/dev/null) || m=
  is_uint "$m" || m=$(/usr/bin/stat -f %m "$1" 2>/dev/null) || m=
  is_uint "$m" && printf '%s\n' "$m"
}

now=$(date +%s)

PAUSE_RECORD="$STATE/.pause-general"
pause_label=
# shellcheck source=bin/fm-autodispatch-pause-lib.sh
. "$SCRIPT_DIR/fm-autodispatch-pause-lib.sh"
task_id=
if [[ "$task_brief" = */brief.md ]]; then
  task_dir=${task_brief%/*}
  brief_id=${task_dir##*/}
  case "$task_dir" in */*) brief_parent=${task_dir%/*} ;; *) brief_parent=. ;; esac
  data_root=$(CDPATH='' builtin cd -- "${FM_DATA_OVERRIDE:-$FM_HOME/data}" 2>/dev/null && pwd -P) || data_root=
  brief_root=$(CDPATH='' builtin cd -- "${brief_parent:-/}" 2>/dev/null && pwd -P) || brief_root=
  if [[ -n "$data_root" && "$data_root" = "$brief_root" &&
    "$brief_id" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ && ! -L "$data_root/$brief_id" ]]; then
    task_id=$brief_id
  fi
fi
if fm_general_pause_applies "$STATE" "$task_id"; then
  pause_label=$(sed -n '2p' "$PAUSE_RECORD" 2>/dev/null | tr -d '\r' | cut -c1-120)
  pause_label=${pause_label:-paused by the captain}
fi
if [ "$mode" = admit ] && [ -n "$pause_label" ]; then
  echo "deferred: lane capacity of this home ($LANE_CONFIG) does not admit another lane: general pause: $pause_label" >&2
  exit 75
fi
if [ "$mode" = publish ]; then
  interval=${FM_LANE_CAPACITY_PUBLISH_INTERVAL:-300}
  is_uint "$interval" || interval=300
  if [ "$interval" -gt 0 ] && m=$(file_mtime "$PUBLISHED") && [ $((now - m)) -lt "$interval" ] && [ "$m" -le "$now" ]; then
    exit 0
  fi
fi
policy=$(python3 -B "$SCRIPT_DIR/fm-lane-capacity-policy.py" "$CONFIG" 2>&1) || {
  policy_error=$policy
  policy=invalid
}
if [ "$policy" = absent ] && [ "$adaptive" -eq 0 ] && [ ! -e "$LANE_CONFIG" ] && [ ! -L "$LANE_CONFIG" ]; then
  case "$mode" in admit|publish) exit 0 ;; esac
fi
# Only a saved retry of this exact task can use a fresh *negative* verdict.
# A refusal at the minimum possible footprint also rejects every measured
# lane. Recovery, a changed reason or a failed probe still requires the
# full check and the actual reservation below.
if [ "$mode" = admit ] && [ "$notice" = 0 ] && [ "$adaptive" = 1 ] && [ "$policy" != invalid ] &&
  [ "${FM_AUTODISPATCH:-}" = 1 ] && [ "${FM_SPAWN_DEFERRED_RETRY:-}" = 1 ] &&
  [ -n "$task_id" ] && [ "$task_id" = "${FM_GOVERNOR_OWNER:-}" ] &&
  [ -s "$STATE/$task_id.spawn-deferred" ] && [ ! -L "$STATE/$task_id.spawn-deferred" ] &&
  [ -f "$STATE/$task_id.spawn-deferred.reason" ] && [ ! -L "$STATE/$task_id.spawn-deferred.reason" ] &&
  [ ! "$LANE_CONFIG" -nt "$STATE/$task_id.spawn-deferred.reason" ]; then
  previous_memory=''
  IFS= read -r previous_memory < "$STATE/$task_id.spawn-deferred.reason" || previous_memory=''
  case "$previous_memory" in
    'machine: memory kept for the owner'|'machine: critical memory contention')
      memory_rc=0
      minimum=$(FM_HOME="$FM_HOME" FM_CONFIG_OVERRIDE="$CONFIG" \
        python3 -B "$SCRIPT_DIR/fm-governor.py" admit session --owner "$task_id" \
          --no-reserve --footprint-gb "$LANE_FOOTPRINT_FLOOR_GB" 2>/dev/null) || memory_rc=$?
      if [ "$memory_rc" = 75 ] && [ "$minimum" = "defer ${previous_memory#machine: }" ]; then
        echo "deferred: lane capacity of this home ($LANE_CONFIG) does not admit another lane: $previous_memory" >&2
        exit 75
      fi ;;
  esac
fi
have_jq=0
command -v jq >/dev/null 2>&1 && have_jq=1
if [ "$have_jq" -eq 0 ]; then
  case "$mode" in
    json) echo "fm-capacity: --json needs jq" >&2; exit 2 ;;
    publish) echo "fm-capacity: --publish needs jq; nothing published" >&2; exit 0 ;;
  esac
fi

# --- lanes ------------------------------------------------------------------
lanes=0
secondmates=0
pr_ready=0
lane_ids=
lane_kind=''
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"

# Every task record costs a validation and up to three Herdr reads per pane on
# the slow path, which took minutes under load and timed out the primary's
# work snapshot. Read each record once without a fork, and list each Herdr
# session's panes once: an absent pane is missing, and a pane whose agent is
# working is a live lane. Anything else still takes the full check.
lane_pane_sessions=()
lane_pane_listings=()
lane_read_record() {  # <file>; reads the record once into lane_record
  lane_record=''
  [ -f "$1" ] && [ ! -L "$1" ] || return 1
  lane_record=$(<"$1") || return 1
  lane_record=$'\n'$lane_record
}
lane_value() {  # <variable> <key> [last]; by default require exactly one field
  local token=$'\n'"$2=" value
  if [ "${3:-}" = last ]; then
    value=${lane_record##*"$token"}
  else
    value=${lane_record#*"$token"}
    case "$value" in *"$token"*) value='' ;; esac
  fi
  [ "$value" != "$lane_record" ] || value=''
  printf -v "$1" '%s' "${value%%$'\n'*}"
}
lane_list_session() {  # <session>; sets lane_listing once per session
  local session=$1 i=0 out rows
  while [ "$i" -lt "${#lane_pane_sessions[@]}" ]; do
    if [ "${lane_pane_sessions[$i]}" = "$session" ]; then
      lane_listing=${lane_pane_listings[$i]}
      [ -n "$lane_listing" ]
      return
    fi
    i=$((i + 1))
  done
  lane_pane_sessions[i]=$session
  lane_pane_listings[i]=''
  fm_backend_source herdr 2>/dev/null || return 1
  out=$(fm_backend_herdr_cli "$session" pane list 2>/dev/null) || return 1
  rows=$(jq -r 'if (.result.panes | type) == "array" then .result.panes[]
    | [.pane_id, (.agent_status // "")] | @tsv else error("no panes") end' <<< "$out" 2>/dev/null) || return 1
  lane_listing=$'\n'$rows
  lane_pane_listings[i]=$lane_listing
}
lane_fast_state() {  # <task-id>; sets lane_state to missing or alive from the listing, else fails
  local session pane backend binding window worktree status
  lane_value session herdr_session; lane_value pane herdr_pane_id; lane_value backend backend
  lane_value binding endpoint_task_id; lane_value window window; lane_value worktree worktree
  [ "$backend" = herdr ] && [ "$binding" = "$1" ] && [ -n "$session" ] && [ -n "$pane" ] &&
    [ "$window" = "$session:$pane" ] && [ -n "$worktree" ] || return 1
  lane_list_session "$session" || return 1
  status=${lane_listing##*$'\n'"$pane"$'\t'}
  if [ "$status" = "$lane_listing" ]; then
    lane_state=missing
  elif [ "${status%%$'\n'*}" = working ]; then
    lane_state=alive
  else
    return 1
  fi
}

for meta in "$STATE"/*.meta; do
  [ -f "$meta" ] || continue
  lane_read_record "$meta" || :
  lane_value lane_kind kind last
  if [ "$lane_kind" = secondmate ]; then
    secondmates=$((secondmates + 1))
  else
    lane_id=${meta##*/}
    lane_id=${lane_id%.meta}
    lane_value lane_gen spawn_gen
    lane_value lane_pr pr last
    lane_state=
    if lane_fast_state "$lane_id"; then
      :
    elif fm_backend_validate_task_endpoint "$meta" "$lane_id" parked-archive >/dev/null 2>&1; then
      lane_state=$(fm_backend_agent_state "$FM_BACKEND_VALIDATED_BACKEND" "$FM_BACKEND_VALIDATED_TARGET" 2>/dev/null) || lane_state=unknown
    else
      lane_state=
    fi
    [ "$lane_state" != dead ] || continue
    if [ "$lane_state" = missing ] && [ ! -e "$STATE/.control-$lane_id.lock" ] && [ ! -L "$STATE/.control-$lane_id.lock" ] &&
      lane_read_record "$STATE/$lane_id.parked"; then
      parked_gen='' park_phase=''
      lane_value parked_gen spawn_gen
      lane_value park_phase park_phase last
      if [ -n "$lane_gen" ] && [ "$lane_gen" = "$parked_gen" ] && [ "$park_phase" = parked ]; then
        continue
      fi
    fi
    lanes=$((lanes + 1))
    lane_ids="$lane_ids$lane_id
"
    [ -z "$lane_pr" ] || pr_ready=$((pr_ready + 1))
  fi
done

# --- config/lane-capacity ---------------------------------------------------
target=none
target_error=
min_avail_gb=
lane_footprint_gb=
min_disk_gb=
max_load1=
max_load5_per_core=
captain_idle=
quota_provider=
pressure_files=
reserve_flags=
expand_path() {
  case "$1" in
    \~/*) printf '%s\n' "${HOME:-}/${1#\~/}" ;;
    /*) printf '%s\n' "$1" ;;
    *) return 1 ;;
  esac
}
target_reason=
config_error() {  # <lineno|-> <published reason> [stderr-only detail]
  if [ "$1" = - ]; then target_reason=$2; else target_reason="line $1: $2"; fi
  target_error="$target_reason${3:+ $3}"
}
parse_lane_config() {
  local line lineno=0 key value rest path seen=
  target=
  while IFS= read -r line || [ -n "$line" ]; do
    lineno=$((lineno + 1))
    line=${line%%#*}
    line=$(printf '%s' "$line" | tr '\t\r' '  ' | sed 's/^ *//; s/ *$//')
    [ -n "$line" ] || continue
    if [ -z "$target" ]; then
      is_uint "$line" && [ "${#line}" -le 9 ] || { config_error "$lineno" "the first line must be the lane cap, one non-negative integer"; return 1; }
      target=$((10#$line))
      continue
    fi
    key=${line%% *}
    rest=
    [ "$key" = "$line" ] || rest=$(printf '%s' "${line#* }" | sed 's/^ *//')
    value=${rest%% *}
    case "$key" in
      min-avail-gb|lane-footprint-gb|min-disk-gb|max-load1|max-load5-per-core|captain-idle|quota-provider|pressure-file|reserve-flag) ;;
      *) config_error "$lineno" "unknown key" "'$key'"; return 1 ;;
    esac
    case "$key" in
      pressure-file|reserve-flag) ;;
      *)
        case " $seen " in *" $key "*) config_error "$lineno" "$key appears more than once"; return 1 ;; esac
        seen="$seen $key"
        [ "$value" = "$rest" ] || { config_error "$lineno" "$key takes one value"; return 1 ;}
        ;;
    esac
    case "$key" in
      min-avail-gb|min-disk-gb|max-load1)
        is_num "$value" || { config_error "$lineno" "$key needs a non-negative number"; return 1; }
        case "$key" in
          min-avail-gb) min_avail_gb=$value ;;
          min-disk-gb) min_disk_gb=$value ;;
          max-load1) max_load1=$value ;;
        esac
        ;;
      max-load5-per-core)
        if ! is_num "$value" || ! num_lt 0 "$value"; then
          config_error "$lineno" "max-load5-per-core needs a positive number"; return 1
        fi
        max_load5_per_core=$value
        ;;
      lane-footprint-gb)
        if ! is_num "$value" || ! num_lt 0 "$value"; then
          config_error "$lineno" "lane-footprint-gb needs a positive number"; return 1
        fi
        lane_footprint_gb=$value
        ;;
      captain-idle)
        is_uint "$value" && [ "${#value}" -le 9 ] && [ "$((10#$value))" -gt 0 ] || { config_error "$lineno" "captain-idle needs a positive number of seconds"; return 1; }
        captain_idle=$((10#$value))
        ;;
      quota-provider)
        case "$value" in ''|*[!a-z0-9-]*) config_error "$lineno" "quota-provider needs one provider name"; return 1 ;; esac
        quota_provider=$value
        ;;
      pressure-file)
        [ -n "$value" ] && [ "$value" = "$rest" ] || { config_error "$lineno" "pressure-file takes one absolute path"; return 1; }
        path=$(expand_path "$value") || { config_error "$lineno" "pressure-file takes one absolute path"; return 1; }
        pressure_files="$pressure_files$path
"
        ;;
      reserve-flag)
        path=$(expand_path "$value") || { config_error "$lineno" "reserve-flag needs an absolute path"; return 1; }
        rest=$(printf '%s' "${rest#"$value"}" | sed 's/^ *//')
        reserve_flags="$reserve_flags$path	${rest:-reserved}
"
        ;;
    esac
  done < "$LANE_CONFIG"
  [ -n "$target" ] || { config_error - "no lane cap: the first line must be one non-negative integer"; return 1; }
}
if [ -e "$LANE_CONFIG" ] || [ -L "$LANE_CONFIG" ]; then
  if [ ! -f "$LANE_CONFIG" ] || [ ! -r "$LANE_CONFIG" ] || ! parse_lane_config; then
    [ -n "$target_error" ] || config_error - "unreadable"
    target_error="config/lane-capacity: $target_error"
    target_reason="config/lane-capacity: $target_reason"
    target=invalid
    min_avail_gb='' lane_footprint_gb='' min_disk_gb='' max_load1='' max_load5_per_core='' captain_idle='' quota_provider='' pressure_files='' reserve_flags=''
  fi
fi
max_load1_per_core=
case "$policy" in
  invalid)
    if [ "$target" != invalid ]; then
      target=invalid
      target_error=$policy_error
      target_reason='lane-capacity-policy: invalid or unreadable'
    fi
    ;;
  absent) ;;
  *)
    if [ -z "$max_load1$max_load5_per_core" ] && [ "$adaptive" -eq 0 ]; then
      read -r max_load1_per_core max_load5_per_core <<< "$policy"
      [ "$max_load1_per_core" != - ] || max_load1_per_core=
      [ "$max_load5_per_core" != - ] || max_load5_per_core=
    fi
    ;;
esac

# A load wait below the strictest admission ceiling can starve as
# admission continues to add work. Unknown configuration must not be guessed.
if [ "$mode" = load_wait ]; then
  is_num "$wait_threshold" || exit 2
  [ "$target" != invalid ] || exit 2
  ceiling=$max_load1
  wait_multiplier=${max_load1_per_core:-$max_load5_per_core}
  if [ "$adaptive" -eq 1 ]; then
    # The governor's contention line replaces the superseded load limits.
    ceiling=$(FM_HOME="$FM_HOME" FM_CONFIG_OVERRIDE="$CONFIG" python3 -B "$SCRIPT_DIR/fm-governor.py" load-ceiling) || exit 2
    wait_multiplier=
  fi
  if [ -n "$wait_multiplier" ]; then
    cores=$(online_cores) || exit 2
    cpu_ceiling=$(awk -v c="$cores" -v m="$wait_multiplier" 'BEGIN {print c * m}')
    if [ -z "$ceiling" ] || num_lt "$cpu_ceiling" "$ceiling"; then ceiling=$cpu_ceiling; fi
  fi
  [ -n "$ceiling" ] || exit 1
  num_lt "$wait_threshold" "$ceiling" || exit 1
  printf '%s\n' "$ceiling"
  exit 0
fi

# --- host probes ------------------------------------------------------------
os=$(uname -s 2>/dev/null) || os=unknown

load1=unknown load5=unknown
if [ "$os" = Darwin ]; then
  loads=$(sysctl -n vm.loadavg 2>/dev/null | tr -d '{}')
else
  loads=$(cat /proc/loadavg 2>/dev/null)
fi
v=$(printf '%s\n' "$loads" | awk '{print $1}')
is_num "$v" && load1=$v
v=$(printf '%s\n' "$loads" | awk '{print $2}')
is_num "$v" && load5=$v

cores=$(online_cores) || cores=unknown

mem_free_pct=unknown
probe_avail_gb=
probe_total_gb=
if [ "$os" = Darwin ]; then
  v=$(sysctl -n kern.memorystatus_level 2>/dev/null)
  is_uint "$v" && mem_free_pct=$v
  v=$(sysctl -n hw.memsize 2>/dev/null)
  if is_uint "$v" && [ "$mem_free_pct" != unknown ]; then
    probe_total_gb=$(awk -v b="$v" 'BEGIN{printf "%.2f", b / 1073741824}')
    probe_avail_gb=$(awk -v b="$v" -v p="$mem_free_pct" 'BEGIN{printf "%.2f", b * p / 100 / 1073741824}')
  fi
else
  v=$(awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} END{if (t > 0 && a != "") printf "%d %.2f %.2f", a * 100 / t, a / 1048576, t / 1048576}' /proc/meminfo 2>/dev/null)
  if [ -n "$v" ]; then
    # shellcheck disable=SC2086
    set -- $v
    mem_free_pct=$1 probe_avail_gb=$2 probe_total_gb=$3
  fi
fi

disk_free_mb=unknown
v=$(df -Pk "$FM_HOME" 2>/dev/null | awk 'NR==2{print int($4 / 1024)}')
is_uint "$v" && disk_free_mb=$v
probe_disks=
[ "$disk_free_mb" = unknown ] || probe_disks="home	$(awk -v m="$disk_free_mb" 'BEGIN{printf "%.1f", m / 1024}')
"

# --- pressure ---------------------------------------------------------------
level_rank() {
  case "$1" in ok) echo 0 ;; warn) echo 1 ;; critical) echo 2 ;; *) echo -1 ;; esac
}
why=
pub_why=
pressure_why=
add_why() {  # <detail> [published text, default the detail; empty publishes nothing]
  why="$why$1
"
  pub_why="$pub_why${2-$1}
"
}
basis=none
level=unknown
beat_age_s=
avail_gb='' total_gb='' runq_per_core='' swap_rate='' mem_stall='' p_load1='' on_battery=''
disks=
first_host=
nfiles=$(printf '%s' "$pressure_files" | grep -c . 2>/dev/null) || nfiles=0
idx=0
worst=-1
while IFS= read -r pfile; do
  [ -n "$pfile" ] || continue
  idx=$((idx + 1))
  label="pressure-file $idx"
  if [ ! -e "$pfile" ]; then
    add_why "$label: beat absent"; continue
  fi
  if [ "$have_jq" -eq 0 ]; then
    add_why "$label: beat unreadable (jq missing)"; continue
  fi
  parsed=$(jq -r '
    def s: tostring | gsub("[\t\n\r\u001f]"; " ");
    def n: if type == "number" then tostring else "" end;
    if type == "object" and .schema == "lookout.beat"
       and ((.schema_version // "") | tostring | startswith("1."))
       and (.machine | type) == "object" then
      ([ "beat",
         ((.host // .machine.id // "") | s),
         (.interval_s | n),
         ((.machine.pressure.level // "") | s),
         (.machine.mem.avail_gb | n), (.machine.mem.total_gb | n),
         (.machine.load.runq_per_core | n), (.machine.mem.swap_rate_pps_1m | n),
         (.machine.mem.psi_some10 | n), (.machine.load.l1 | n),
         (if .machine.on_battery == true then "true" elif .machine.on_battery == false then "false" else "" end)
       ] | join("\u001f")),
      ((.machine.pressure.why // [])[] | "why\u001f" + s),
      ((.machine.beat.errors // [])[] | "error\u001f" + s),
      ((.machine.disks // [])[] | select(type == "object") | "disk\u001f" + ((.label // "disk") | s) + "\u001f" + (.free_gb | n))
    else "foreign" end' "$pfile" 2>/dev/null) || parsed=
  case "$parsed" in
    beat*) ;;
    foreign*) add_why "$label: not a lookout.beat 1.x document"; continue ;;
    *) add_why "$label: beat unreadable"; continue ;;
  esac
  IFS=$'\x1f' read -r _ host interval blevel b_avail b_total b_runq b_swap b_stall b_l1 b_batt <<EOF
$(printf '%s\n' "$parsed" | head -1)
EOF
  case "$host" in *[!A-Za-z0-9._-]*) host= ;; esac
  [ -z "$host" ] || label=$host
  [ -n "$first_host" ] || first_host=$host
  is_num "$interval" && ! num_lt "$interval" 1 || interval=15
  m=$(file_mtime "$pfile") || m=$now
  age=$((now - m)); [ "$age" -ge 0 ] || age=0
  if ! num_lt "$((age))" "$(awk -v i="$interval" 'BEGIN{print 4 * i + 0.001}')"; then
    add_why "$label: beat $age s old"; continue
  fi
  rank=$(level_rank "$blevel")
  if [ "$rank" -lt 0 ]; then
    add_why "$label: beat has no pressure level"; continue
  fi
  num_lt "$age" "$(awk -v i="$interval" 'BEGIN{print 2 * i + 0.001}')" || add_why "$label: beat $age s old"
  prefix=
  [ "$nfiles" -le 1 ] || prefix="$label: "
  errs=
  nerrs=0
  nwhy=0
  while IFS=$'\x1f' read -r kind a b; do
    case "$kind" in
      why)
        add_why "$prefix$a" ""
        pressure_why="${pressure_why:+$pressure_why; }$prefix$a"
        nwhy=$((nwhy + 1))
        ;;
      error) errs="${errs:+$errs; }$a"; nerrs=$((nerrs + 1)) ;;
      disk) disks="$disks${prefix:+$label }$a	$b
" ;;
    esac
  done <<EOF
$(printf '%s\n' "$parsed" | sed 1d)
EOF
  [ "$nwhy" -eq 0 ] || pub_why="$pub_why${prefix}pressure_why=$nwhy
"
  [ -z "$errs" ] || add_why "${prefix}beat errors: $errs" "${prefix}beat_errors=$nerrs"
  [ "$b_batt" != true ] || on_battery=true
  [ "$rank" -le "$worst" ] || worst=$rank
  if [ "$basis" != beat ]; then
    basis=beat beat_age_s=$age
    avail_gb=$b_avail total_gb=$b_total runq_per_core=$b_runq swap_rate=$b_swap
    mem_stall=$b_stall p_load1=$b_l1
    [ "$b_batt" != false ] || [ -n "$on_battery" ] || on_battery=false
  fi
done <<EOF
$pressure_files
EOF

probe_cpu=0 probe_mem=0 probe_disk=0
if [ -n "$max_load1_per_core" ] && [ "$load1" != unknown ] && [ "$cores" != unknown ] &&
  awk -v l="$load1" -v c="$cores" -v k="$max_load1_per_core" 'BEGIN{exit !(l >= c * k)}'; then
  probe_cpu=1
fi
[ "$mem_free_pct" != unknown ] && [ "$mem_free_pct" -lt "$MEM_FREE_MIN_PCT" ] && probe_mem=1
[ "$disk_free_mb" != unknown ] && [ "$disk_free_mb" -lt "$DISK_FREE_MIN_MB" ] && probe_disk=1

if [ "$basis" = beat ]; then
  case "$worst" in 0) level=ok ;; 1) level=warn ;; 2) level=critical ;; esac
elif [ "$load1" != unknown ] || [ "$mem_free_pct" != unknown ] || [ "$disk_free_mb" != unknown ]; then
  basis=probe level=ok
  [ "$load1" = unknown ] || p_load1=$load1
  avail_gb=$probe_avail_gb total_gb=$probe_total_gb
  if [ "$load1" != unknown ] && [ "$cores" != unknown ]; then
    runq_per_core=$(awk -v l="$load1" -v c="$cores" 'BEGIN{printf "%.2f", l / c}')
  fi
  disks=$probe_disks
  [ "$probe_cpu" -eq 0 ] || { level=warn; add_why "load $load1 on $cores cores"; }
  [ "$probe_mem" -eq 0 ] || { level=warn; add_why "memory $mem_free_pct% free"; }
  [ "$probe_disk" -eq 0 ] || { level=warn; add_why "disk $disk_free_mb MB free"; }
fi

# --- reserve ----------------------------------------------------------------
reserve_flag=not-configured
reserve_label=
while IFS='	' read -r rpath rlabel; do
  [ -n "$rpath" ] || continue
  [ "$reserve_flag" = present ] && continue
  reserve_flag=absent
  if [ -e "$rpath" ]; then
    reserve_flag=present reserve_label=$rlabel
  fi
done <<EOF
$reserve_flags
EOF

# --- verdict ----------------------------------------------------------------
constraints=
review_existing=true
reasons=
pub_reasons=
add_constraint() {  # <name> <reason> [published reason, default the reason]
  case ",$constraints," in *",$1,"*) ;; *) constraints=${constraints:+$constraints,}$1 ;; esac
  # These two limits defer launches; the primary can still examine a worker
  # already admitted. Other constraints retain their existing broader hold.
  case "$1" in load|pause) ;; *) review_existing=false ;; esac
  reasons="$reasons$2
"
  pub_reasons="$pub_reasons${3-$2}
"
}
if [ "$adaptive" -eq 0 ] && [ -n "$max_load5_per_core" ] && [ "$load5" != unknown ] && [ "$cores" != unknown ] &&
  [ -f "$task_brief" ] && grep -Fqx -- 'Dispatch CPU: heavy' "$task_brief" &&
  awk -v l="$load5" -v c="$cores" -v m="$max_load5_per_core" 'BEGIN{exit !(l >= c * m)}'; then
  add_constraint cpu "cpu: sustained load $load5 on $cores cores reaches $max_load5_per_core per core"
fi
if [ "$basis" = probe ]; then
  [ "$probe_cpu" -eq 0 ] || add_constraint cpu "cpu: load $load1 on $cores cores reaches $max_load1_per_core per core"
  [ "$probe_mem" -eq 0 ] || add_constraint memory "memory: $mem_free_pct% free"
  [ "$probe_disk" -eq 0 ] || add_constraint disk "disk: $disk_free_mb MB free"
fi
lim_avail=${avail_gb:-$probe_avail_gb}
lim_load1=$p_load1
[ -n "$lim_load1" ] || [ "$load1" = unknown ] || lim_load1=$load1
lim_disks=${disks:-$probe_disks}
lim_total=${total_gb:-$probe_total_gb}
reserve_gb=$min_avail_gb
[ -n "$reserve_gb" ] || [ -z "$lim_total" ] || reserve_gb=$(awk -v t="$lim_total" 'BEGIN{r = t / 10; if (r < 1) r = 1; print int(r * 100 + 0.5) / 100}')
footprint_gb=$lane_footprint_gb footprint_basis=configured measured_lanes=0
[ "$adaptive" -eq 0 ] || footprint_gb=
if [ -z "$footprint_gb" ]; then
  footprint_gb=$LANE_FOOTPRINT_DEFAULT_GB footprint_basis=default
  rss_kb=
  [ "$lanes" -eq 0 ] || rss_kb=$(python3 "$SCRIPT_DIR/fm-worker-processes.py" footprint "$STATE" 2>/dev/null | awk '$2 ~ /^[0-9]+$/ {print $2}')
  measured_lanes=$(printf '%s' "$rss_kb" | grep -c . 2>/dev/null) || measured_lanes=0
  if [ "$measured_lanes" -gt 0 ]; then
    footprint_basis=measured
    footprint_gb=$(printf '%s\n' "$rss_kb" | sort -n | awk -v f="$LANE_FOOTPRINT_FLOOR_GB" '
      {v[NR] = $1} END {i = int(NR * 0.75); if (i < NR * 0.75) i++; g = int(v[i] / 1048576 * 100 + 0.5) / 100; if (g < f) g = f; print g}')
  fi
fi
footprint_text="$footprint_basis"
[ "$footprint_basis" != measured ] || footprint_text="measured over $measured_lanes lanes"
lanes_fit=
if [ "$adaptive" -eq 0 ] && [ -n "$lim_avail" ] && [ -n "$reserve_gb" ]; then
  lanes_fit=$(awk -v a="$lim_avail" -v r="$reserve_gb" -v f="$footprint_gb" 'BEGIN{n = int((a - r) / f + 1e-9); if (n < 0) n = 0; print n}')
  [ "$lanes_fit" -gt 0 ] ||
    add_constraint memory "memory: no room for a $footprint_gb GB lane ($footprint_text): $lim_avail GB available, $reserve_gb GB kept"
fi
if [ -n "$min_disk_gb" ]; then
  while IFS='	' read -r dlabel dfree; do
    [ -n "$dfree" ] || continue
    num_lt "$dfree" "$min_disk_gb" && add_constraint disk "disk: $dlabel $dfree GB free, under $min_disk_gb GB"
  done <<EOF
$lim_disks
EOF
fi
case "$level" in
  warn|critical)
    [ "$adaptive" -eq 1 ] || [ "$basis" != beat ] || add_constraint pressure "pressure $level${pressure_why:+: $pressure_why}" "pressure $level"
    ;;
esac
if [ "$adaptive" -eq 0 ] && [ -n "$max_load1" ] && [ -n "$lim_load1" ] && ! num_lt "$lim_load1" "$max_load1"; then
  add_constraint load "load: $lim_load1 over its max-load1 $max_load1"
fi
if [ "$adaptive" -eq 0 ] && [ "$notice" -eq 1 ] && [ -n "$max_load1" ] && [ -n "$lim_load1" ] &&
  awk -v l="$lim_load1" -v m="$max_load1" 'BEGIN{exit !(l + 1 > m)}'; then
  add_constraint load "load: $lim_load1 is less than 1 below max-load1 $max_load1"
fi
if [ "$notice" -eq 1 ] && [ "$basis" = probe ] && [ "$probe_cpu" -eq 0 ] && [ -n "$max_load1_per_core" ] &&
  [ "$load1" != unknown ] && [ "$cores" != unknown ] &&
  awk -v l="$load1" -v c="$cores" -v k="$max_load1_per_core" 'BEGIN{exit !(l + 1 > c * k)}'; then
  add_constraint load "load: $load1 is less than 1 below the limit of $max_load1_per_core per core on $cores cores"
fi
if [ "$adaptive" -eq 0 ] && [ -z "$constraints" ] && is_uint "$target" && [ "$lanes" -lt "$target" ] &&
  [ -f "$STATE/.last-lane-launch" ] && launched_at=$(file_mtime "$STATE/.last-lane-launch"); then
  if [ "$launched_at" -le "$now" ] && [ "$((now - launched_at))" -lt "$LANE_LOAD_SAMPLE_SECS" ]; then
    add_constraint settling "launch: observing load after a recent worker start"
  fi
fi
[ "$reserve_flag" != present ] || add_constraint reserve "captain reserve: $reserve_label"
[ -z "$pause_label" ] || add_constraint pause "general pause: $pause_label"
[ "$on_battery" != true ] || add_constraint battery "on battery"

governor_verdict=
if [ "$adaptive" -eq 1 ]; then
  # The governor admits one agent session at a time against the measured
  # machine; the next launch asks again with this one counted.
  governor_verdict=$(FM_HOME="$FM_HOME" FM_CONFIG_OVERRIDE="$CONFIG" \
    python3 -B "$SCRIPT_DIR/fm-governor.py" admit session --no-reserve --footprint-gb "$footprint_gb")
  case "$governor_verdict" in
    admit\ *) lanes_fit=1 ;;
    *) add_constraint machine "machine: ${governor_verdict#defer }" ;;
  esac
fi

free_lanes=unknown
admit=false
case "$target" in
  none)
    if [ "$policy" = absent ] && [ "$adaptive" -eq 0 ]; then
      admission_reason=no-target review_existing=false
    elif [ -n "$constraints" ]; then
      free_lanes=0 admission_reason=$constraints
    else
      free_lanes=${lanes_fit:-unknown} admission_reason=ok admit=true
    fi
    ;;
  invalid) admission_reason=invalid-target; review_existing=false ;;
  *)
    free_lanes=$((target - lanes))
    [ "$free_lanes" -ge 0 ] || free_lanes=0
    [ -z "$lanes_fit" ] || [ "$lanes_fit" -ge "$free_lanes" ] || free_lanes=$lanes_fit
    if [ -n "$constraints" ]; then
      free_lanes=0
      admission_reason=$constraints
    elif [ "$free_lanes" -gt 0 ]; then
      admission_reason=ok
      admit=true
    else
      admission_reason=full
      reasons="full: $lanes of $target lanes
"
      pub_reasons=$reasons
    fi
    ;;
esac

# --- admit ------------------------------------------------------------------
if [ "$mode" = admit ]; then
  if [ "$target" = invalid ]; then
    echo "fm-capacity: $target_error" >&2
    exit 1
  fi
  if [ "$admit" = true ] && [ "$adaptive" -eq 1 ] && [ "$notice" -eq 0 ] && [ -n "${FM_GOVERNOR_OWNER:-}" ]; then
    # Hold the admitted launch's place until its session registers.
    if ! governor_verdict=$(FM_HOME="$FM_HOME" FM_CONFIG_OVERRIDE="$CONFIG" python3 -B "$SCRIPT_DIR/fm-governor.py" \
      admit session --owner "$FM_GOVERNOR_OWNER" --footprint-gb "$footprint_gb"); then
      admit=false
      reasons="machine: ${governor_verdict#defer }
"
    fi
  fi
  [ "$admit" = true ] && exit 0
  echo "deferred: lane capacity of this home ($LANE_CONFIG) does not admit another lane: $(printf '%s' "$reasons" | paste -sd ';' - | sed 's/;/; /g')" >&2
  exit 75
fi

read -r test_slots test_occupied test_waiting < <(python3 -B "$SCRIPT_DIR/fm_test_slots.py" 2>/dev/null) || true

# A project-pool refusal applies only to the saved dispatch. Feeding it back
# into home admission would stop the retry that can free a slot.
# shellcheck source=bin/fm-dispatch-wait-lib.sh
. "$SCRIPT_DIR/fm-dispatch-wait-lib.sh"
project_waits=
for wait in "$STATE"/*.dispatch-wait; do
  id=${wait##*/}; id=${id%.dispatch-wait}
  [[ "$id" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || continue
  [ ! -e "$STATE/$id.meta" ] && [ ! -L "$STATE/$id.meta" ] || continue
  fm_dispatch_wait_read "$id" && [ "$FM_DISPATCH_WAIT_TRIGGER" = treehouse-slot-available ] || continue
  dispatch="$STATE/$id.spawn-deferred"
  fm_dispatch_wait_has_request "$dispatch" || continue
  IFS= read -r project < "$dispatch" || continue
  project=${project##*/}
  [[ -n "$project" && "$project" != *[[:cntrl:]]* ]] || continue
  project_waits+="$id"$'\t'"$project"$'\n'
done

# --- report -----------------------------------------------------------------
if [ "$mode" = report ]; then
  printf 'capacity: free_lanes=%s reason=%s lanes=%s target=%s secondmates=%s load1=%s cores=%s mem_free_pct=%s disk_free_mb=%s review_existing=%s\n' \
    "$free_lanes" "$admission_reason" "$lanes" "$target" "$secondmates" "$load1" "$cores" "$mem_free_pct" "$disk_free_mb" "$review_existing"

  case "$target" in
    none) echo "Lanes: $lanes running, no configured cap, open lanes: $free_lanes." ;;
    invalid) echo "Lanes: $lanes running, target unreadable ($target_error)." ;;
    *) echo "Lanes: $lanes running of $target target, $free_lanes open." ;;
  esac
  [ "$secondmates" -eq 0 ] || echo "Secondmates: $secondmates (hold no lane)."
  mem_text="${mem_free_pct}%"; [ "$mem_free_pct" != unknown ] || mem_text=unknown
  disk_text="$disk_free_mb MB"; [ "$disk_free_mb" != unknown ] || disk_text=unknown
  echo "Host: load $load1 on $cores cores, memory free $mem_text, disk free $disk_text."
  [ -z "$lanes_fit" ] || echo "Memory: $lim_avail GB available, $reserve_gb GB kept, $footprint_gb GB per lane ($footprint_text): room for $lanes_fit more."
  if [ -n "$pressure_files" ]; then
    why_text=$(printf '%s' "$why" | paste -sd ';' - | sed 's/;/; /g')
    echo "Pressure: $level from $basis${why_text:+ ($why_text)}."
  fi
  [ "$admission_reason" = no-target ] || [ -z "$constraints" ] || echo "Constrained: $constraints - hold new dispatch until it clears."
  while IFS=$'\t' read -r id project; do
    [ -n "$id" ] || continue
    printf 'Project %s (%s): Treehouse pool is full (last dispatch attempt).\n' "$project" "$id"
  done <<< "$project_waits"

  if [ -n "$target_error" ]; then
    echo "fm-capacity: $target_error" >&2
    exit 1
  fi
  exit 0
fi

# --- document (--json, --publish) -------------------------------------------
home=main
if [ -f "$FM_HOME/.fm-secondmate-home" ] && [ ! -L "$FM_HOME/.fm-secondmate-home" ]; then
  IFS= read -r v < "$FM_HOME/.fm-secondmate-home" 2>/dev/null || v=
  v=$(printf '%s' "$v" | tr -d '[:space:]')
  case "$v" in ''|*[!A-Za-z0-9._-]*) ;; *) home=$v ;; esac
fi
machine=$first_host
if [ -z "$machine" ]; then
  machine=$(hostname 2>/dev/null) || machine=
  machine=${machine%%.*}
fi

project_names=
for p in "$PROJECTS"/*/; do
  [ -d "$p" ] || continue
  project_names="$project_names$(basename "$p")
"
done

boot_id='' boot_epoch='' uptime_s=''
if [ "$os" = Darwin ]; then
  v=$(sysctl -n kern.boottime 2>/dev/null | sed -n 's/^[^0-9]*sec = \([0-9][0-9]*\).*/\1/p')
  if is_uint "$v"; then
    boot_id=$v boot_epoch=$v uptime_s=$((now - v))
  fi
else
  IFS= read -r boot_id < /proc/sys/kernel/random/boot_id 2>/dev/null || boot_id=
  boot_epoch=$(awk '/^btime /{print $2}' /proc/stat 2>/dev/null)
  uptime_s=$(awk '{print int($1)}' /proc/uptime 2>/dev/null)
  is_uint "$boot_epoch" || boot_epoch=
  is_uint "$uptime_s" || uptime_s=
fi
prev_boot_id='' prev_boots='[]'
if [ -f "$PUBLISHED" ]; then
  prev_boot_id=$(jq -r 'if (.boot_id | type) == "string" then .boot_id else "" end' "$PUBLISHED" 2>/dev/null) || prev_boot_id=
  prev_boots=$(jq -c 'if (.boots | type) == "array" then [.boots[] | select(type == "number")] else [] end' "$PUBLISHED" 2>/dev/null) || prev_boots='[]'
  [ -n "$prev_boots" ] || prev_boots='[]'
fi
new_boot=
if [ -n "$boot_id" ] && [ -n "$boot_epoch" ] && [ "$boot_id" != "$prev_boot_id" ]; then
  new_boot=$boot_epoch
fi

watcher_age=
if m=$(file_mtime "$STATE/.last-watcher-beat"); then
  watcher_age=$((now - m)); [ "$watcher_age" -ge 0 ] || watcher_age=0
fi

captain=not-configured
if [ -n "$captain_idle" ]; then
  captain=unknown
  if [ -f "$STATE/.afk-contract" ] &&
    [ "$(FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE "$SCRIPT_DIR/fm-afk-contract.sh" mode 2>/dev/null)" = away ]; then
    captain=away
  elif [ "$os" = Darwin ]; then
    v=$(ioreg -c IOHIDSystem 2>/dev/null | awk '/HIDIdleTime/{print int($NF / 1000000000); exit}')
    if is_uint "$v"; then
      if [ "$v" -lt "$captain_idle" ]; then captain=present; else captain=idle; fi
    fi
  fi
fi

quota_json=null
if [ -n "$quota_provider" ]; then
  runway=unknown
  if command -v quota-axi >/dev/null 2>&1; then
    # shellcheck source=bin/fm-timeout-lib.sh
    . "$SCRIPT_DIR/fm-timeout-lib.sh"
    qout=$(fm_run_timed "$QUOTA_TIMEOUT" quota-axi --json --provider "$quota_provider" --max-age 15m 2>/dev/null) || qout=
    v=$(printf '%s' "$qout" | jq -r --arg p "$quota_provider" '
      [.providers[]? | select(.provider == $p) | .quotaSemantics.effectiveAvailability[]?
       | select(.scope == "all_models") | .runway.status | strings] | first // empty' 2>/dev/null) || v=
    case "$v" in ''|*[!a-z_]*) ;; *) runway=$v ;; esac
  fi
  quota_json=$(jq -cn --arg p "$quota_provider" --arg r "$runway" '{provider: $p, runway: $r}')
fi

cap_status=ok
case "$target" in none) cap_status=none ;; invalid) cap_status=invalid ;; esac
verdict_reasons=$pub_reasons
[ "$admission_reason" != no-target ] || verdict_reasons="no lane policy or cap configured
"
[ "$target" != invalid ] || verdict_reasons="$target_reason
"

doc=$(jq -n \
  --argjson now "$now" --arg home "$home" --arg machine "$machine" \
  --arg lanes "$lanes" --arg pr_ready "$pr_ready" --arg lane_ids "$lane_ids" \
  --arg target "$target" --arg cap_status "$cap_status" --arg projects "$project_names" --arg project_waits "$project_waits" \
  --arg level "$level" --arg why "$pub_why" --arg basis "$basis" --arg beat_age "$beat_age_s" \
  --arg avail "$avail_gb" --arg total "$total_gb" --arg runq "$runq_per_core" \
  --arg swap "$swap_rate" --arg stall "$mem_stall" --arg load1 "$p_load1" \
  --arg battery "$on_battery" --arg disks "$disks" \
  --arg uptime "$uptime_s" --arg boot_id "$boot_id" --argjson prev_boots "$prev_boots" \
  --arg new_boot "$new_boot" --argjson kept "$BOOTS_KEPT" --arg watcher_age "$watcher_age" \
  --arg reserve_flag "$reserve_flag" --arg reserve_label "$reserve_label" \
  --arg captain "$captain" --argjson quota "$quota_json" \
  --arg reserve "$reserve_gb" --arg footprint "$footprint_gb" --arg footprint_basis "$footprint_basis" \
  --arg measured_lanes "$measured_lanes" --arg lanes_fit "$lanes_fit" --arg lane_footprint "$lane_footprint_gb" \
  --arg min_avail "$min_avail_gb" --arg min_disk "$min_disk_gb" --arg max_load1 "$max_load1" \
  --arg max_load1_per_core "$max_load1_per_core" --arg max_load5_per_core "$max_load5_per_core" \
  --arg test_slots "$test_slots" --arg test_occupied "$test_occupied" --arg test_waiting "$test_waiting" \
  --arg governor_profile "$governor_profile" --arg governor_verdict "$governor_verdict" \
  --arg admit "$admit" --argjson review_existing "$review_existing" --arg free_lanes "$free_lanes" --arg reasons "$verdict_reasons" '
  def num: if . == "" then null else tonumber + 0 end;
  def lines: split("\n") | map(select(. != ""));
  {schema: "fm-lane-capacity.v1", generated_epoch: $now, home: $home, machine: $machine,
   lanes: {count: ($lanes | tonumber), pr_ready: ($pr_ready | tonumber), ids: ($lane_ids | lines)},
   cap: {target: (if $cap_status == "ok" then ($target | tonumber) else null end), status: $cap_status},
   projects: ($projects | lines),
   project_waits: [$project_waits | lines[] | split("\t") | {task: .[0], project: .[1], reason: "treehouse-pool"}],
   pressure: {level: $level, why: ($why | lines), basis: $basis, beat_age_s: ($beat_age | num),
     avail_gb: ($avail | num), total_gb: ($total | num), runq_per_core: ($runq | num),
     swap_rate_pps_1m: ($swap | num), mem_stall_pct: ($stall | num), load1: ($load1 | num),
     on_battery: (if $battery == "" then null else $battery == "true" end),
     disks: [$disks | lines[] | split("\t") | {label: .[0], free_gb: (.[1] // "" | num)}]},
   uptime_s: ($uptime | num), boot_id: (if $boot_id == "" then null else $boot_id end),
   boots: (($prev_boots + (if $new_boot == "" then [] else [$new_boot | tonumber] end)) | .[-$kept:]),
   watcher_beat_age_s: ($watcher_age | num),
   reserve: {flag: $reserve_flag, label: (if $reserve_label == "" then null else $reserve_label end)},
   captain: $captain, quota: $quota,
   governor: {profile: $governor_profile, verdict: (if $governor_verdict == "" then null else $governor_verdict end),
     superseded_limits: (if $governor_profile == "off" then [] else ["min_avail_gb", "lane_footprint_gb", "max_load1", "max_load1_per_core", "max_load5_per_core"] end)},
   limits: {min_avail_gb: ($min_avail | num), lane_footprint_gb: ($lane_footprint | num),
     min_disk_gb: ($min_disk | num), max_load1: ($max_load1 | num), max_load1_per_core: ($max_load1_per_core | num),
     max_load5_per_core: ($max_load5_per_core | num)},
   memory: {reserve_gb: ($reserve | num), lane_footprint_gb: ($footprint | num), footprint_basis: $footprint_basis,
     measured_lanes: ($measured_lanes | tonumber), lanes_fit: ($lanes_fit | num)},
   test_slots: {slots: ($test_slots | num), occupied: ($test_occupied | num), waiting_runs: ($test_waiting | num)},
   verdict: {admit: ($admit == "true"), review_existing: $review_existing, free_lanes: ($free_lanes | if . == "unknown" then null else tonumber end),
     reasons: ($reasons | lines)}}') || {
  echo "fm-capacity: could not assemble the lane capacity document" >&2
  [ "$mode" = publish ] && exit 0
  exit 1
}

if [ "$why" != "$pub_why" ] || [ "$reasons" != "$pub_reasons" ]; then
  printf '%s' "$why" | sed 's/^/fm-capacity: pressure: /' >&2
  printf '%s' "$reasons" | sed 's/^/fm-capacity: reason: /' >&2
fi
if [ "$mode" = json ]; then
  printf '%s\n' "$doc"
  if [ -n "$target_error" ]; then
    echo "fm-capacity: $target_error" >&2
    exit 1
  fi
  exit 0
fi

# --publish
[ -z "$target_error" ] || echo "fm-capacity: $target_error (published as invalid)" >&2
if [ ! -d "$STATE" ]; then
  echo "fm-capacity: no state directory at $STATE; nothing published" >&2
  exit 0
fi
tmp=$(mktemp "$STATE/.lane-capacity.json.XXXXXX" 2>/dev/null) || {
  echo "fm-capacity: cannot create a temporary file in $STATE; nothing published" >&2
  exit 0
}
if chmod 600 "$tmp" && printf '%s\n' "$doc" > "$tmp" && mv -f "$tmp" "$PUBLISHED"; then
  exit 0
fi
rm -f "$tmp"
echo "fm-capacity: could not write $PUBLISHED" >&2
exit 0
