#!/usr/bin/env bash
# fm-diag.sh - Firstmate's always-on, anonymized diagnostic event log.
#
# Usage: bin/fm-diag.sh path              print the log directory
#        bin/fm-diag.sh emit EVENT K=V...  append one event (for non-bash callers)
#        bin/fm-diag.sh export OUTPUT.zip  export anonymized events
#        bin/fm-diag.sh id TEXT           print the local anonymized id of TEXT
#        bin/fm-diag.sh report [--task ID] [--hours N] [--stalled-after SECONDS] [--json]
# Sourced by bash callers for fm_diag_emit, fm_diag_hook_begin and
# fm_diag_hook_end. Sourcing has no side effects.
#
# WHY. Slowness, stuck wakes and leaking workers were diagnosed by asking the
# captain what happened. These records let an agent answer from the log alone.
# They share the directory and line shape of the Deck and extension logs
# written by fm_diagnostics.py (firstmate-extensiones), as component
# "firstmate": <root>/firstmate/events.jsonl, where <root> is
# $FM_DIAGNOSTICS_HOME, else ~/Library/Logs/Firstmate/Diagnostics on macOS,
# else ${XDG_STATE_HOME:-~/.local/state}/firstmate/diagnostics. The Deck's own
# events (snapshot.read/error with duration_ms, anim.*, layout, overlay.*) are
# in <root>/deck/events.jsonl beside it.
#
# LINE: {"t":"<UTC ISO-8601 ms>","c":"firstmate","e":EVENT,"v":"unknown","r":"unknown",...fields}
# EVENTS AND FIELDS (the single owner of this schema; unknown events and
# fields are dropped):
#   hook.run        hook harness role session run ms rc event tool timeout_s outcome
#                   one PreToolUse or Stop hook; session is the
#                   harness pid, role primary|worker
#                   stop-autoarm includes its intentional wait, outside
#                   the blocking latency budget. A policy refusal, guard
#                   continuation or native wake retains its real rc.
#                   A native Codex worker reports its server pid, command
#                   basename or slot, hook event, unambiguous tool or unknown,
#                   configured seconds and terminal outcome instead of a
#                   shell return code. A timeout needs the runner's verdict.
#   hook.observer   harness role session outcome
#                   bound Codex worker telemetry coverage, never a hook run
#   pretool.wake    run result rev ms obs_us belts relay relay_rc checker
#                   owner_ms relay_ms lib_ms elig_ms snapshot qbytes grant
#                   filter_ms class_ms
#                   reval_ms visited held slow_ms slow_kind memo_fast
#                   memo_sum memo_hit memo_miss - one lock-owner wake path of
#                   bin/fm-pretool-check.sh, joined to its hook.run and
#                   wake-context stage by run; its header owns the fields
#   operation.stage operation stage run ms rc - one completed diagnostic stage;
#                   fm_diag_step marks every step of bootstrap, the session
#                   start's wake-queue stage (session-wake-queue) and the wake
#                   drain (wake-drain), so a slow run names its slow step
#   operation.flow  operation phase stage previous run task item ms step_ms rc
#                   outcome wait_ms exec_ms paused_ms cpu_ms peak_kib reason
#                   one start, stage transition or end. An unmatched start is
#                   evidence of missing completion, never proof of a hang.
#   task.state      task state - a published lifecycle edge without the note
#   host.sample     level profile busy_milli pool_milli cores_milli available_mib load_milli
#                   active queued paused - bounded governor measurements
#   disk.sample     total_kib free_kib - existing home volume probe
#   session.stage   stage ms - one completed bin/fm-session-start.sh stage
#   session.start   ms rc last_stage budget_s source harness session - the
#                   whole run; last_stage only when it was cut short
#   wake.present    home actor row kind age_s presented_at eligible_age_s proof held
#                   first complete presentation, with the total and eligible waits
#   wake.ack        home actor row kind age_s after_present_s acknowledged_at - acknowledgement;
#                   age_s is its wait from queueing (attention latency)
#   obligation.overdue category obligation - one overdue page from
#                   bin/fm-obligation-lib.sh; obligation is its anonymized key
#   work.snapshot   caller ms lock_ms result tasks - one fm_work.py snapshot
#   work.lock       verb mode result ms wait_ms hold_ms - total lock wait and
#                   hold per measured verb. Inherited mode measures the span
#                   within that verb, not the enclosing owner's transaction.
#   worker.procs    task harness procs zombies rss_mb - one worker's process
#                   scope, sampled by the watcher every FM_DIAG_SAMPLE_SECS (300)
#   session.link    task harness result reason - launch/bind outcome; no transcript paths
#   integration.ok  task project request - the approved local default ref advanced
# Value kinds: integers stay numbers; `task` is replaced by "live-" plus 16
# hex of sha256(local salt + id), the same id kind fm_diagnostics uses (run
# `fm-diag.sh id <task-id>` to find a task's id on this machine); project,
# request and obligation use the same representation with a type prefix. Every other
# value must be a short token [A-Za-z0-9._-], else it is dropped. No paths,
# commands, titles or free text are ever written.
#
# NEVER CHANGES THE CALLER. Every helper ignores its own failures, writes one
# short O_APPEND line, and hook timing preserves the hook's exit status.
# FM_DIAGNOSTICS=0 disables recording. events.jsonl rotates to events.1.jsonl
# past 10 MB (checked on about one write in 64).
# Hook times start when the hook script starts, so interpreter startup is not
# included.

fm_diag_dir() {
  if [ -n "${FM_DIAGNOSTICS_HOME:-}" ]; then
    FM_DIAG_DIR=$FM_DIAGNOSTICS_HOME/firstmate
  else
    case "${OSTYPE:-}" in
      darwin*) FM_DIAG_DIR=$HOME/Library/Logs/Firstmate/Diagnostics/firstmate ;;
      *) FM_DIAG_DIR=${XDG_STATE_HOME:-$HOME/.local/state}/firstmate/diagnostics/firstmate ;;
    esac
  fi
}

fm_diag_now_ms() {  # sets FM_DIAG_MS
  local raw=${EPOCHREALTIME:-} sec frac
  case "$raw" in
    *[0-9][.,][0-9]*)
      sec=${raw%%[.,]*} frac=${raw#*[.,]}000
      FM_DIAG_MS=$(( sec * 1000 + 10#${frac:0:3} ))
      return 0 ;;
  esac
  # Stock macOS Bash has no EPOCHREALTIME and date has no %N.
  # Keep the same one-child bound and retain subsecond measurements.
  if command -v perl >/dev/null 2>&1 &&
      FM_DIAG_MS=$(perl -MTime::HiRes=time -e 'print int(time()*1000)' 2>/dev/null) &&
      [[ $FM_DIAG_MS =~ ^[0-9]{1,15}$ ]]; then
    return 0
  fi
  FM_DIAG_MS=$(( $(date +%s) * 1000 ))
}

fm_diag_schema() {  # <event> -> FM_DIAG_FIELDS
  case "$1" in
    hook.run) FM_DIAG_FIELDS='hook harness role session run ms rc event tool timeout_s outcome' ;;
    hook.observer) FM_DIAG_FIELDS='harness role session outcome' ;;
    pretool.wake) FM_DIAG_FIELDS='run result rev ms obs_us belts relay relay_rc checker owner_ms relay_ms lib_ms elig_ms snapshot qbytes grant filter_ms class_ms reval_ms visited held slow_ms slow_kind memo_fast memo_sum memo_hit memo_miss' ;;
    operation.stage) FM_DIAG_FIELDS='operation stage run ms rc' ;;
    operation.flow) FM_DIAG_FIELDS='operation phase stage previous run task item ms step_ms rc outcome wait_ms exec_ms paused_ms cpu_ms peak_kib reason' ;;
    task.state) FM_DIAG_FIELDS='task state' ;;
    host.sample) FM_DIAG_FIELDS='level profile busy_milli pool_milli cores_milli available_mib load_milli active queued paused' ;;
    disk.sample) FM_DIAG_FIELDS='total_kib free_kib' ;;
    session.stage) FM_DIAG_FIELDS='stage ms' ;;
    session.start) FM_DIAG_FIELDS='ms rc last_stage budget_s source harness session' ;;
    wake.present) FM_DIAG_FIELDS='home actor row kind age_s presented_at eligible_age_s proof held' ;;
    wake.ack) FM_DIAG_FIELDS='home actor row kind age_s after_present_s acknowledged_at' ;;
    obligation.overdue) FM_DIAG_FIELDS='category obligation' ;;
    work.snapshot) FM_DIAG_FIELDS='caller ms lock_ms result tasks' ;;
    work.lock) FM_DIAG_FIELDS='verb mode result ms wait_ms hold_ms' ;;
    worker.procs) FM_DIAG_FIELDS='task harness procs zombies rss_mb' ;;
    context.relay) FM_DIAG_FIELDS='task result reason' ;;
    session.link) FM_DIAG_FIELDS='task harness result reason' ;;
    integration.ok) FM_DIAG_FIELDS='task project request' ;;
    *) return 1 ;;
  esac
}

fm_diag_id() {  # <text> -> stdout live-<16 hex>
  local salt hash
  fm_diag_dir
  # The salt is read once per process and directory, without a process: a
  # watcher poll can name a hundred obligations.
  if [ "${_FM_DIAG_SALT_DIR:-}" = "$FM_DIAG_DIR" ] && [ -n "${_FM_DIAG_SALT:-}" ]; then
    salt=$_FM_DIAG_SALT
  else
    [ ! -L "$FM_DIAG_DIR/.salt" ] && { [ ! -e "$FM_DIAG_DIR/.salt" ] || [ -f "$FM_DIAG_DIR/.salt" ]; } || return 1
    if [ ! -s "$FM_DIAG_DIR/.salt" ]; then
      mkdir -p "$FM_DIAG_DIR" 2>/dev/null || return 1
      ( umask 077
        tmp=$(mktemp "$FM_DIAG_DIR/.salt.XXXXXX") || exit 1
        trap 'rm -f -- "$tmp"' EXIT
        od -An -N32 -tx1 /dev/urandom | tr -d ' \n' > "$tmp"
        [ -s "$tmp" ] && { ln "$tmp" "$FM_DIAG_DIR/.salt" || [ -s "$FM_DIAG_DIR/.salt" ]; }
      ) 2>/dev/null || return 1
    fi
    salt=
    IFS= read -r salt < "$FM_DIAG_DIR/.salt" 2>/dev/null || [ -n "$salt" ] || return 1
    _FM_DIAG_SALT=$salt _FM_DIAG_SALT_DIR=$FM_DIAG_DIR
  fi
  if command -v sha256sum >/dev/null 2>&1; then
    hash=$(printf '%s%s' "$salt" "$1" | sha256sum)
  else
    hash=$(printf '%s%s' "$salt" "$1" | shasum -a 256)
  fi
  printf 'live-%s\n' "${hash:0:16}"
}

fm_diag_emit() {  # <event> [key=value ...]
  [ "${FM_DIAGNOSTICS:-1}" != 0 ] || return 0
  local event=$1 pair key value fields stamp file
  fm_diag_schema "$event" || return 0
  shift
  fields=''
  for pair in "$@"; do
    key=${pair%%=*} value=${pair#*=}
    case " $FM_DIAG_FIELDS " in *" $key "*) ;; *) continue ;; esac
    case "$key:$value" in *:'') continue ;; esac
    case "$event:$key" in
      hook.observer:outcome)
        case "$value" in local-no-stream|subscribed|no-eligible-hooks) ;; *) continue ;; esac ;;
      operation.flow:operation)
        case "$value" in spawn|park|resume|relaunch|interrupt|exit|teardown|suite|remote-lint) ;; *) continue ;; esac ;;
      operation.flow:phase)
        case "$value" in begin|step|end) ;; *) continue ;; esac ;;
      operation.flow:stage|operation.flow:previous)
        case "$value" in
          entry|admission|validate|task-lock|preflight|capacity|reservation|checkout|reclaim|endpoint|wiring|publish|launch|confirm|commit) ;;
          control-lock|prepare|checkpoint|park-check|stop-jobs|stop-agent|resume-check|restore|resolve|quiesce|worktree|records) ;;
          queue|remote|remote-connect|remote-queue|remote-run|remote-return|host-slot|local|requeue|fallback|executing) ;;
          *) continue ;;
        esac ;;
      operation.flow:outcome)
        case "$value" in ok|failed|timeout|deferred|interrupted) ;; *) continue ;; esac ;;
      operation.flow:reason)
        case "$value" in checkout-timeout|capacity|remote-timeout|remote-unavailable|transport|pressure|cancelled|control-busy|session-busy|memory|cpu|disk|quota|paused) ;; *) continue ;; esac ;;
      operation.flow:task) ;;
      host.sample:profile)
        case "$value" in dedicated|agents-first|occasional) ;; *) continue ;; esac ;;
      host.sample:level)
        case "$value" in ok|high|critical) ;; *) continue ;; esac ;;
      operation.flow:item)
        [[ $value =~ ^live-[0-9a-f]{16}$ ]] || continue ;;
      operation.flow:run)
        [[ $value =~ ^f[0-9]+-[0-9]+-[0-9]+$ ]] || continue ;;
      operation.flow:*|host.sample:*|disk.sample:*)
        [[ $value =~ ^[0-9]{1,15}$ ]] || continue ;;
      task.state:state)
        case "$value" in
          created|starting|working|paused|blocked|resolved|needs-decision|captain-held|ready|done|failed) ;;
          *) continue ;;
        esac ;;
      wake.present:kind|wake.ack:kind)
        case "$value" in signal|stale|check|heartbeat) ;; *) value=other ;; esac ;;
      pretool.wake:slow_kind)
        case "$value" in signal|stale|check|heartbeat|obligation|procevent-remote-reply|future-hold) ;; *) value=other ;; esac ;;
      pretool.wake:result)
        case "$value" in not-owner|relay-due|no-queue|quiet|pending) ;; *) continue ;; esac ;;
      pretool.wake:relay)
        case "$value" in off|due|interval|error|absent|ran) ;; *) continue ;; esac ;;
      pretool.wake:belts)
        case "$value" in none|a|c|w|ac|aw|cw|acw) ;; *) continue ;; esac ;;
      pretool.wake:rev|pretool.wake:checker)
        [[ $value =~ ^[0-9a-f]{12}$ ]] || continue
        fields+=",\"$key\":\"$value\""
        continue ;;
      pretool.wake:*)
        [[ $value =~ ^-?[0-9]{1,15}$ ]] || continue ;;
    esac
    if [[ "$key" = task || "$key" = project || "$key" = request || "$key" = obligation ]]; then
      local identity=$value
      [ "$key" = task ] || identity="$key:$value"
      if [ "$event" = operation.flow ] && [ "$identity" = "${_FM_FLOW_TASK:-}" ] &&
        [[ ${_FM_FLOW_HASH:-} =~ ^live-[0-9a-f]{16}$ ]]; then
        value=$_FM_FLOW_HASH
      else
        value=$(fm_diag_id "$identity") || continue
      fi
      fields+=",\"$key\":\"$value\""
    elif [[ $value =~ ^-?[0-9]{1,15}$ ]]; then
      fields+=",\"$key\":$((10#${value#-} * ${value%%[0-9]*}1))"
    elif [[ $value =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,39}$ ]]; then
      fields+=",\"$key\":\"$value\""
    fi
  done
  if [[ ${_fm_event_time:-} =~ ^[0-9]{1,15}$ ]]; then
    FM_DIAG_MS=$_fm_event_time
  else
    fm_diag_now_ms
  fi
  if ! TZ=UTC0 printf -v stamp '%(%Y-%m-%dT%H:%M:%S)T' "$(( FM_DIAG_MS / 1000 ))" 2>/dev/null; then
    # Bash 3.2 has no %T. Formatting a fresh clock reading can move an
    # event almost a second into the future and hide a just-finished step.
    # shellcheck disable=SC2016 # UTC fields are Perl array values.
    if ! stamp=$(perl -e '
      my @utc = gmtime(shift);
      die unless @utc;
      printf "%04d-%02d-%02dT%02d:%02d:%02d", $utc[5]+1900, $utc[4]+1, @utc[3,2,1,0];
    ' "$(( FM_DIAG_MS / 1000 ))" 2>/dev/null); then
      case "${OSTYPE:-}" in
        darwin*) stamp=$(date -u -r "$(( FM_DIAG_MS / 1000 ))" +%Y-%m-%dT%H:%M:%S 2>/dev/null) || return 0 ;;
        *) stamp=$(python3 -IB -c 'import sys, time; print(time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(int(sys.argv[1]))))' \
          "$(( FM_DIAG_MS / 1000 ))" 2>/dev/null) || return 0 ;;
      esac
    fi
  fi
  printf -v stamp '%s.%03d+00:00' "$stamp" "$(( FM_DIAG_MS % 1000 ))"
  fm_diag_dir
  [ -d "$FM_DIAG_DIR" ] || mkdir -p "$FM_DIAG_DIR" 2>/dev/null || return 0
  file=$FM_DIAG_DIR/events.jsonl
  [ ! -L "$file" ] && { [ ! -e "$file" ] || [ -f "$file" ]; } || return 0
  if [ $(( RANDOM % 64 )) -eq 0 ] && [ -n "$(find "$file" -size +10240k 2>/dev/null)" ]; then
    mv -f "$file" "$FM_DIAG_DIR/events.1.jsonl" 2>/dev/null || true
  fi
  [ -f "$file" ] || (umask 077; set -C; : > "$file") 2>/dev/null || [ -f "$file" ] || return 0
  printf '{"t":"%s","c":"firstmate","e":"%s","v":"unknown","r":"unknown"%s}\n' \
    "$stamp" "$event" "$fields" 2>/dev/null >> "$file" || true
  return 0
}

# Keep one local clock per command. No background reporter or sampling loop.
# Hash the task once per invocation, even for an acquisition with many steps.
fm_diag_flow_begin() {  # <operation> <task or empty> [stage] [suite basename]
  _FM_FLOW_RUN=
  [ "${FM_DIAGNOSTICS:-1}" != 0 ] || return 0
  _FM_FLOW_OPERATION=$1 _FM_FLOW_TASK=$2 _FM_FLOW_STAGE=${3:-entry}
  _FM_FLOW_HASH='' _FM_FLOW_ITEM='' _FM_FLOW_REASON=''
  fm_diag_now_ms
  _FM_FLOW_START=$FM_DIAG_MS _FM_FLOW_LAST=$FM_DIAG_MS
  _FM_FLOW_RUN="f${BASHPID:-$$}-$FM_DIAG_MS-$RANDOM"
  if [ -n "$2" ]; then
    _FM_FLOW_HASH=$(fm_diag_id "$2" 2>/dev/null) || _FM_FLOW_TASK=''
  fi
  if [ -n "${4:-}" ]; then
    _FM_FLOW_ITEM=$(fm_diag_id "suite:$4" 2>/dev/null) || _FM_FLOW_ITEM=''
  fi
  local _fm_event_time=$FM_DIAG_MS
  fm_diag_emit operation.flow operation="$1" task="$_FM_FLOW_TASK" item="$_FM_FLOW_ITEM" \
    phase=begin stage="$_FM_FLOW_STAGE" run="$_FM_FLOW_RUN" ms=0 || :
}

fm_diag_flow_step() {  # <next stage>
  [ -n "${_FM_FLOW_RUN:-}" ] && [ "$1" != "$_FM_FLOW_STAGE" ] || return 0
  fm_diag_now_ms
  local now=$FM_DIAG_MS _fm_event_time=$FM_DIAG_MS
  fm_diag_emit operation.flow operation="$_FM_FLOW_OPERATION" task="$_FM_FLOW_TASK" item="$_FM_FLOW_ITEM" \
    phase=step stage="$1" previous="$_FM_FLOW_STAGE" run="$_FM_FLOW_RUN" \
    ms="$((now - _FM_FLOW_START))" step_ms="$((now - _FM_FLOW_LAST))" || :
  _FM_FLOW_LAST=$now _FM_FLOW_STAGE=$1
}

fm_diag_resource_reason() {  # <admission diagnostic> -> category only
  [ -n "${_FM_FLOW_RUN:-}" ] || return 0
  case "$1" in
    *"memory kept for the owner"*|*"critical memory contention"*|*"memory: "*) _FM_FLOW_REASON=memory ;;
    *"CPU budget"*|*"cpu: "*) _FM_FLOW_REASON=cpu ;;
    *"disk: "*) _FM_FLOW_REASON=disk ;;
    *"quota"*|*"credits"*) _FM_FLOW_REASON=quota ;;
    *"general pause"*) _FM_FLOW_REASON=paused ;;
    *) _FM_FLOW_REASON=capacity ;;
  esac
}

fm_diag_flow_end() {  # <actual status> [reason]
  [ -n "${_FM_FLOW_RUN:-}" ] || return 0
  local rc=$1 outcome reason=${2:-$_FM_FLOW_REASON}
  case "$rc" in
    0) outcome=ok ;; 75|76|78) outcome=deferred ;; 124) outcome=timeout ;;
    129|130|137|143) outcome=interrupted ;; *) outcome=failed ;;
  esac
  case "$reason" in checkout-timeout|remote-timeout) outcome=timeout ;; esac
  fm_diag_now_ms
  local _fm_event_time=$FM_DIAG_MS
  fm_diag_emit operation.flow operation="$_FM_FLOW_OPERATION" task="$_FM_FLOW_TASK" item="$_FM_FLOW_ITEM" \
    phase=end stage="$_FM_FLOW_STAGE" run="$_FM_FLOW_RUN" outcome="$outcome" rc="$rc" \
    reason="$reason" ms="$((FM_DIAG_MS - _FM_FLOW_START))" \
    step_ms="$((FM_DIAG_MS - _FM_FLOW_LAST))" || :
  _FM_FLOW_RUN=
}

# Harness name of a process word (comm, argv0 or a node script path).
_fm_diag_harness_word() {  # <word> -> FM_DIAG_HARNESS or return 1
  case "/$1/" in */claude/*) FM_DIAG_HARNESS=claude; return 0 ;; esac
  case "${1##*/}" in
    claude|codex)
      FM_DIAG_HARNESS=${1##*/}; return 0 ;;
  esac
  return 1
}

# Nearest harness ancestor: FM_DIAG_HARNESS and FM_DIAG_SESSION (its pid).
# Linux reads /proc without forking; other systems take one ps listing.
fm_diag_harness() {
  local pid=${1:-$PPID} line rest comm argv
  FM_DIAG_HARNESS=unknown FM_DIAG_SESSION=
  if [ -r /proc/$$/stat ]; then
    for _ in 1 2 3 4 5 6 7 8; do
      [ -r "/proc/$pid/comm" ] || return 0
      read -r comm < "/proc/$pid/comm" 2>/dev/null || return 0
      argv=()
      mapfile -d '' -n 2 argv < "/proc/$pid/cmdline" 2>/dev/null || true
      if _fm_diag_harness_word "$comm" || _fm_diag_harness_word "${argv[0]:-}" \
        || _fm_diag_harness_word "${argv[1]:-}"; then
        FM_DIAG_SESSION=$pid
        return 0
      fi
      read -r line < "/proc/$pid/stat" 2>/dev/null || return 0
      rest=${line##*) }
      read -r _ pid _ <<< "$rest"
      [ "${pid:-0}" -gt 1 ] 2>/dev/null || return 0
    done
    return 0
  fi
  read -r FM_DIAG_SESSION FM_DIAG_HARNESS < <(ps -axo pid=,ppid=,comm= 2>/dev/null | awk -v start="$pid" '
    { p = $1; parent[p] = $2; $1 = ""; $2 = ""; sub(/^ +/, ""); comm[p] = $0 }
    END {
      pid = start
      for (i = 0; i < 8 && pid > 1; i++) {
        c = comm[pid]; n = c; sub(/.*\//, "", n)
        if (("/" c "/") ~ /\/claude\//) { print pid, "claude"; exit }
        if (n ~ /^(claude|codex)$/) { print pid, n; exit }
        pid = parent[pid]
      }
      print "-", "unknown"
    }') || true
  [ "${FM_DIAG_SESSION:--}" != - ] || FM_DIAG_SESSION=
  [ -n "${FM_DIAG_HARNESS:-}" ] || FM_DIAG_HARNESS=unknown
}

fm_diag_stage_begin() {  # <operation> <stage>
  [ "${FM_DIAGNOSTICS:-1}" != 0 ] || return 0
  FM_DIAG_OPERATION=$1 FM_DIAG_STAGE_NAME=$2
  fm_diag_now_ms
  FM_DIAG_STAGE_START=$FM_DIAG_MS
}

fm_diag_stage_end() {  # [status]
  local rc=${1:-0} now
  [ -n "${FM_DIAG_STAGE_START:-}" ] || return 0
  fm_diag_now_ms
  local _fm_event_time=$FM_DIAG_MS
  now=$FM_DIAG_MS
  [ "$now" -ge "$FM_DIAG_STAGE_START" ] || now=$FM_DIAG_STAGE_START
  fm_diag_emit operation.stage operation="$FM_DIAG_OPERATION" stage="$FM_DIAG_STAGE_NAME" \
    run="$$" ms="$((now - FM_DIAG_STAGE_START))" rc="$rc"
  FM_DIAG_STAGE_START=
}

fm_diag_stage_next() {  # <stage> [previous-status]
  local operation=${FM_DIAG_OPERATION:-} rc=${2:-0}
  fm_diag_stage_end "$rc"
  [ "$operation" != cleanup ] || fm_diag_flow_step "$1" 2>/dev/null || :
  [ -z "$operation" ] || fm_diag_stage_begin "$operation" "$1"
}

# Step clock. fm_diag_step <operation> <next-step> closes this process's
# running step with one operation.stage event and starts the next; an empty
# next step only closes. It starts no process, so a caller can mark every step
# of a slow path and the log alone names the step that took the time.
fm_diag_step() {  # <operation> <next-step>|''
  [ "${FM_DIAGNOSTICS:-1}" != 0 ] || return 0
  local now
  fm_diag_now_ms
  local _fm_event_time=$FM_DIAG_MS
  now=$FM_DIAG_MS
  [ -z "${FM_DIAG_STEP:-}" ] ||
    fm_diag_emit operation.stage operation="$FM_DIAG_STEP_OPERATION" stage="$FM_DIAG_STEP" \
      run="$$" ms="$(( now - FM_DIAG_STEP_START ))" rc=0
  FM_DIAG_STEP_OPERATION=$1 FM_DIAG_STEP=$2 FM_DIAG_STEP_START=$now
}

fm_diag_hook_begin() {  # <hook-name>; pair with an EXIT trap running fm_diag_hook_end
  [ "${FM_DIAGNOSTICS:-1}" != 0 ] || return 0
  FM_DIAG_HOOK=$1
  fm_diag_now_ms
  FM_DIAG_HOOK_START=$FM_DIAG_MS
}

# Use protocol verdicts where available. A long duration by itself never
# establishes a timeout. Do not log payloads, commands or terminal text.
fm_diag_hook_result() {  # <hook> <status> [protocol verdict]
  FM_DIAG_HOOK_EVENT=''
  case "$1" in
    pretool|pretool-*) FM_DIAG_HOOK_EVENT=PreToolUse ;;
    stop-*) FM_DIAG_HOOK_EVENT=Stop ;;
  esac
  case "$1:$2:${3:-}" in
    stop-autoarm:2:native-wake) FM_DIAG_HOOK_RESULT=native-wake ;;
    stop-autoarm:0:waiting) FM_DIAG_HOOK_RESULT=wait-ended ;;
    stop-autoarm:2:*) FM_DIAG_HOOK_RESULT=recovery ;;
    stop-guard:2:*) FM_DIAG_HOOK_RESULT=continuation ;;
    pretool:2:*|pretool-*:2:deny|pretool-*:0:deny) FM_DIAG_HOOK_RESULT=policy-denied ;;
    *:0:*) FM_DIAG_HOOK_RESULT=completed ;;
    *:129:*|*:130:*|*:137:*|*:143:*) FM_DIAG_HOOK_RESULT=interrupted ;;
    *) FM_DIAG_HOOK_RESULT=failed ;;
  esac
}

fm_diag_hook_end() {  # [status] [protocol verdict]
  local rc=${1:-$?} role=primary
  [ -n "${FM_DIAG_HOOK_START:-}" ] || return "$rc"
  fm_diag_now_ms
  fm_diag_harness
  [ -z "${FM_WORKER_PROCESS_SCOPE:-}" ] || role=worker
  fm_diag_hook_result "$FM_DIAG_HOOK" "$rc" "${2:-${DECISION:-}}"
  fm_diag_emit hook.run hook="$FM_DIAG_HOOK" harness="$FM_DIAG_HARNESS" role="$role" \
    session="$FM_DIAG_SESSION" run="$$" ms="$(( FM_DIAG_MS - FM_DIAG_HOOK_START ))" rc="$rc" \
    event="$FM_DIAG_HOOK_EVENT" outcome="$FM_DIAG_HOOK_RESULT"
  FM_DIAG_HOOK_START=''
  return "$rc"
}

# Invoked asynchronously by the combined PreToolUse hook under its reporter
# deadline. Timings are captured before launch, so log I/O is outside them.
fm_diag_pretool() {  # <run> <parent> <role> <rc> <ms> <seatbelts-ms> <wake-context-ms> <root> <checker> [wake fields...]
  local run=$1 parent=$2 role=$3 rc=$4 ms=$5 belts_ms=$6 wake_ms=$7 root=$8 checker=$9
  local rev='' sum=''
  shift 9
  fm_diag_harness "$parent"
  fm_diag_hook_result pretool "$rc"
  fm_diag_emit hook.run hook=pretool harness="$FM_DIAG_HARNESS" role="$role" \
    session="$FM_DIAG_SESSION" run="$run" ms="$ms" rc="$rc" \
    event="$FM_DIAG_HOOK_EVENT" outcome="$FM_DIAG_HOOK_RESULT"
  if [ -n "$belts_ms" ]; then
    fm_diag_emit operation.stage operation=pretool stage=seatbelts run="$run" ms="$belts_ms" rc=0
  fi
  if [ -n "$wake_ms" ]; then
    fm_diag_emit operation.stage operation=pretool stage=wake-context run="$run" ms="$wake_ms" rc=0
  fi
  [ "$#" -gt 0 ] || return 0
  rev=$(git -C "$root" rev-parse --verify HEAD) || rev=''
  if [ -n "$checker" ]; then
    if command -v sha256sum >/dev/null 2>&1; then
      sum=$(sha256sum < "$checker") || sum=''
    else
      sum=$(shasum -a 256 < "$checker") || sum=''
    fi
  fi
  sum=${sum%% *}
  fm_diag_emit pretool.wake run="$run" rev="${rev:0:12}" checker="${sum:0:12}" "$@"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case "${1:-}" in
    pretool) [ "$#" -ge 10 ] || exit 2; shift; fm_diag_pretool "$@" ;;
    path) fm_diag_dir; printf '%s\n' "$FM_DIAG_DIR" ;;
    report) shift; fm_diag_dir; exec python3 -IB "$(dirname "${BASH_SOURCE[0]}")/fm_durations.py" "$FM_DIAG_DIR" "$@" ;;
    emit) [ "$#" -ge 2 ] || exit 2; shift; fm_diag_emit "$@" ;;
    export) [ "$#" -eq 2 ] || exit 2; fm_diag_dir; python3 "$(dirname "${BASH_SOURCE[0]}")/fm-diag-export.py" "$FM_DIAG_DIR" "$2" ;;
    id) [ "$#" -eq 2 ] || exit 2; fm_diag_id "$2" ;;
    *) sed -n '3,9p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
  esac
fi
