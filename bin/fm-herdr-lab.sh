#!/usr/bin/env bash
# Provision and operate an isolated Herdr lab session without risking the live
# fleet session.
#
# Usage:
#   fm-herdr-lab.sh name <label>
#   fm-herdr-lab.sh prepare <session>
#   fm-herdr-lab.sh provision <session>
#   fm-herdr-lab.sh recover <session>
#   fm-herdr-lab.sh run <session> <herdr arguments...>
#   fm-herdr-lab.sh viewer start <session>
#   fm-herdr-lab.sh viewer stop <session>
#   fm-herdr-lab.sh stop <session>
#   fm-herdr-lab.sh teardown <session>
#
# Session names must begin with "fm-lab-". The helper reserves "default"
# and the Herdr session resolved from the calling home's backend environment.
# The name command sanitizes the label, caps it at 16 characters, and appends
# process/random suffixes to keep generated socket paths short.
# Every Herdr call made here carries --session <session>: trailing, or
# immediately before the first -- delimiter so it stays a Herdr option instead
# of becoming a passthrough argument such as an agent start argument.
# The run command rejects caller-supplied --session flags, any leading option
# before the subcommand, all session lifecycle operations, and every server
# operation.
# Session stop is available only through guarded stop or teardown, and session
# delete is available only through teardown.
# Both paths perform a fresh refuse-default check immediately before each
# destructive call, including a comparison against the recorded fleet.
# Provision records the running fleet session as a fleet-state tripwire.
# An existing lab keeps that identity even if the calling home now resolves
# another fleet. The helper also checks the current fleet and requires both
# identities to stay unchanged through teardown.
# For explicitly enabled test-runner labs, the caller-side observer performs
# only a fresh Herdr session list. All lab operations use the isolated profile.
# FM_HERDR_LAB_LIVE_FLEET_SESSION selects the verified caller fleet and
# FM_HERDR_LAB_LIVE_EXPECT_DEFAULT sets the expected default state for the
# lifecycle test (true, false or absent).
# recover is explicit operator recovery of an exact owned nondefault lab whose
# tripwire was lost: it records the CURRENT fleet session before subsequent teardown,
# reports that the original snapshot is unavailable, and never replaces an
# existing tripwire or performs lifecycle actions. Never call it automatically.
# The viewer command attaches or detaches one real foreground Herdr client on
# an owned lab session over a fixed 40-row by 120-column pty;
# bin/fm-herdr-lab-viewer.py owns the pty mechanics.
# Start succeeds only when that session reports a foreground client and the
# recorded viewer process still matches its launch identity.
# Stop signals only identity-matched recorded processes and retains its
# ownership record until detach is confirmed or the session is stopped or
# absent; teardown refuses when that stop cannot be confirmed.
set -u

fm_herdr_lab_error() {
  echo "fm-herdr-lab: $*" >&2
}

fm_herdr_lab_fleet_session() {
  # Use the same resolver as the Herdr backend, without changing the caller's environment.
  (
    # shellcheck source=bin/backends/herdr.sh
    . "$(dirname "${BASH_SOURCE[0]}")/backends/herdr.sh" || exit 1
    fm_backend_herdr_session
  )
}

fm_herdr_lab_validate_name() { # <session>
  local name=${1:-} fleet
  fleet=$(fm_herdr_lab_fleet_session) || return 1
  if [ "$name" = "$fleet" ]; then
    fm_herdr_lab_error "refusing fleet session '$name'"
    return 1
  fi
  [[ "$name" =~ ^fm-lab-[a-zA-Z0-9][a-zA-Z0-9_-]*$ ]] && return 0
  case "$name" in
    default) fm_herdr_lab_error "refusing session name 'default'" ;;
    '') fm_herdr_lab_error "refusing an empty session name" ;;
    *) fm_herdr_lab_error "session name must start with 'fm-lab-' and contain only letters, digits, underscores, or dashes: $name" ;;
  esac
  return 1
}

fm_herdr_lab_state_dir() {
  printf '%s' "${FM_HERDR_LAB_STATE_DIR:-${TMPDIR:-/tmp}/fm-herdr-lab-${UID}}"
}

fm_herdr_lab_tripwire_path() { # <session>
  printf '%s/%s.fleet-state.json' "$(fm_herdr_lab_state_dir)" "$1"
}

fm_herdr_lab_raw() { # <session> <herdr arguments...>
  local name=$1 i
  shift
  local -a args=("$@")
  for ((i = 0; i < ${#args[@]}; i++)); do
    [ "${args[i]}" = -- ] || continue
    HERDR_SESSION="$name" herdr "${args[@]:0:i}" --session "$name" "${args[@]:i}"
    return
  done
  HERDR_SESSION="$name" herdr "$@" --session "$name"
}

fm_herdr_lab_session_list() { # <session>
  fm_herdr_lab_raw "$1" session list --json
}

fm_herdr_lab_fleet_state() { # <lab-session> <session-list-json> <fleet-session>
  local name=$1 sessions=$2 fleet=$3 snapshot
  [ "$name" != "$fleet" ] || { fm_herdr_lab_error "refusing fleet session as lab"; return 1; }
  if [ -n "${FM_TEST_HERDR_OBSERVER:-}${FM_TEST_HERDR_FLEET:-}" ]; then
    python3 -IB "$(dirname "${BASH_SOURCE[0]}")/fm_herdr_lab_observer.py" observe "$name" "$fleet" <<< "$sessions"
    return $?
  fi
  snapshot=$(printf '%s' "$sessions" | jq -ces --arg fleet "$fleet" '
    select(length == 1) | .[0].sessions | select(type == "array") as $sessions
    | [$sessions[] | select(.default == true)] as $defaults
    | select(($defaults | length) <= 1 and all($defaults[]; .name == "default"))
    | [$sessions[] | select(.name == $fleet)]
    | select(length == 1) | .[0]
    | select(.running == true and .default == ($fleet == "default"))
    | select(.socket_path | type == "string" and length > 0)
    | .socket_path as $socket
    | select([$sessions[] | select(.socket_path == $socket)] | length == 1)
    | {name, default, running, socket_path}
  ' 2>/dev/null) || {
    fm_herdr_lab_error "fleet-state tripwire requires a unique running identity for '$fleet'"
    return 1
  }
  printf '%s\n' "$snapshot"
}

fm_herdr_lab_prepare() { # <session>
  local name=$1 sessions state_dir tripwire fleet
  fm_herdr_lab_validate_name "$name" || return 1
  command -v herdr >/dev/null 2>&1 || { fm_herdr_lab_error "herdr is required"; return 1; }
  command -v jq >/dev/null 2>&1 || { fm_herdr_lab_error "jq is required"; return 1; }

  sessions=$(fm_herdr_lab_session_list "$name" 2>/dev/null) || {
    fm_herdr_lab_error "cannot list Herdr sessions before provisioning '$name'"
    return 1
  }
  if printf '%s' "$sessions" | jq -e --arg name "$name" '.sessions[]? | select(.name == $name)' >/dev/null 2>&1; then
    fm_herdr_lab_error "session '$name' already exists; refusing to adopt or overwrite it"
    return 1
  fi

  state_dir=$(fm_herdr_lab_state_dir)
  tripwire=$(fm_herdr_lab_tripwire_path "$name")
  mkdir -p "$state_dir" || return 1
  [ ! -e "$tripwire" ] || {
    fm_herdr_lab_error "tripwire already exists for '$name'; refusing ambiguous ownership"
    return 1
  }
  fleet=$(fm_herdr_lab_fleet_session) || return 1
  fm_herdr_lab_fleet_state "$name" "$sessions" "$fleet" > "$tripwire" || {
    rm -f "$tripwire"
    return 1
  }
}

fm_herdr_lab_recover() { # <exact-owned-session>
  local name=$1 tripwire snapshot sessions fleet
  fm_herdr_lab_validate_name "$name" || return 1
  fm_herdr_lab_refuse_if_default "$name" || return 1
  tripwire=$(fm_herdr_lab_tripwire_path "$name")
  [ ! -e "$tripwire" ] || {
    fm_herdr_lab_error "tripwire exists for '$name'; recovery never replaces evidence"
    return 1
  }
  sessions=$(fm_herdr_lab_session_list "$name" 2>/dev/null) || {
    fm_herdr_lab_error "cannot read Herdr sessions for the fleet-state tripwire"
    return 1
  }
  fleet=$(fm_herdr_lab_fleet_session) || return 1
  snapshot=$(fm_herdr_lab_fleet_state "$name" "$sessions" "$fleet") || return 1
  mkdir -p "$(fm_herdr_lab_state_dir)" || return 1
  (set -C; printf '%s\n' "$snapshot" > "$tripwire") || return 1
  fm_herdr_lab_error "recovered '$name': original tripwire unavailable; current fleet session recorded for subsequent teardown only"
}

fm_herdr_lab_refuse_if_default() { # <session> [expected-current-fleet-state]
  local name=$1 expected_current=${2:-} info tripwire
  fm_herdr_lab_validate_name "$name" || return 1
  info=$(fm_herdr_lab_session_list "$name" 2>/dev/null) || {
    fm_herdr_lab_error "refusing destructive call because session list failed"
    return 1
  }
  if ! printf '%s' "$info" | jq -es --arg name "$name" '
    select(length == 1) | .[0].sessions | select(type == "array")
    | [.[] | select(.name == $name)]
    | length == 1 and .[0].default == false
  ' >/dev/null 2>&1; then
    fm_herdr_lab_error "refusing destructive call for '$name': expected one non-default lab session"
    return 1
  fi
  tripwire=$(fm_herdr_lab_tripwire_path "$name")
  if [ -n "$expected_current" ] || [ -f "$tripwire" ]; then
    fm_herdr_lab_check_tripwire "$name" "$info" "$expected_current" >/dev/null || return 1
  fi
}

fm_herdr_lab_cli() { # <session> <herdr arguments...>
  local name=$1 arg
  shift
  fm_herdr_lab_validate_name "$name" || return 1
  [ "$#" -gt 0 ] || { fm_herdr_lab_error "run requires Herdr arguments"; return 1; }
  case "$1" in
    -*)
      fm_herdr_lab_error "run forbids a leading option before the Herdr subcommand; it could shift a server or session lifecycle operation past the guard or subvert session isolation"
      return 1
      ;;
  esac
  for arg in "$@"; do
    case "$arg" in
      --session|--session=*)
        fm_herdr_lab_error "run forbids caller-supplied --session; the helper supplies the lab session"
        return 1
        ;;
    esac
  done
  case "$1 ${2:-}" in
    "server "*)
      fm_herdr_lab_error "run forbids server operations; use provision for the named lab server"
      return 1
      ;;
    "session list") ;;
    "session "*)
      fm_herdr_lab_error "run forbids session lifecycle operations; use guarded teardown"
      return 1
      ;;
  esac
  fm_herdr_lab_raw "$name" "$@"
}

# --- foreground viewer ------------------------------------------------------
#
# Herdr counts a client as the session's foreground viewer only once that
# client reports a usable window grid, so a zero-sized pty attaches nothing and
# leaves `terminal title clear` answering no_foreground_client. Attaching a
# real viewer is what lets a test drive the live-client teardown paths instead
# of only their detached halves. bin/fm-herdr-lab-viewer.py owns the pty and
# environment mechanics; the guards below own who may be attached to.
# Per-session locks are deliberately absent: generated fm-lab-<label>-$$-$RANDOM
# names have no caller that starts one viewer concurrently, so locks add risk.
# A subsecond interrupt window and SIGKILL residue are accepted in this isolated
# lab helper because teardown drops any stray viewer connection with the session.

readonly fm_herdr_lab_viewer_timeout_seconds=5
readonly fm_herdr_lab_viewer_launcher_grace_seconds=6

fm_herdr_lab_viewer_record_path() { # <session>
  printf '%s/%s.viewer' "$(fm_herdr_lab_state_dir)" "$1"
}

fm_herdr_lab_viewer_log_path() { # <session>
  printf '%s/%s.viewer.log' "$(fm_herdr_lab_state_dir)" "$1"
}

fm_herdr_lab_viewer_launcher_path() {
  printf '%s/fm-herdr-lab-viewer.py' "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
}

# Prints the session's current foreground-client reason, or nothing when it
# cannot be read.
fm_herdr_lab_viewer_reason() { # <session>
  local name=$1 out
  out=$(fm_herdr_lab_cli "$name" terminal title clear 2>/dev/null) || return 1
  printf '%s' "$out" | jq -r '.result.reason // empty' 2>/dev/null
}

fm_herdr_lab_process_start() { # <pid>
  LC_ALL=C ps -p "$1" -o lstart= 2>/dev/null | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

fm_herdr_lab_process_parent() { # <pid>
  LC_ALL=C ps -p "$1" -o ppid= 2>/dev/null | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

fm_herdr_lab_viewer_recorded_value() { # <session> <key>
  local record value
  record=$(fm_herdr_lab_viewer_record_path "$1")
  [ -f "$record" ] || return 1
  value=$(sed -n "s/^$2=//p" "$record" | head -n 1)
  [ -n "$value" ] || return 1
  printf '%s' "$value"
}

fm_herdr_lab_viewer_owned_pair() { # <session>
  local launcher_pid viewer_pid launcher_start viewer_start current_start parent_pid
  launcher_pid=$(fm_herdr_lab_viewer_recorded_value "$1" launcher_pid) || return 1
  viewer_pid=$(fm_herdr_lab_viewer_recorded_value "$1" viewer_pid) || return 1
  case "$launcher_pid:$viewer_pid" in
    *[!0-9:]*) return 1 ;;
  esac
  launcher_start=$(fm_herdr_lab_viewer_recorded_value "$1" launcher_start) || return 1
  viewer_start=$(fm_herdr_lab_viewer_recorded_value "$1" viewer_start) || return 1
  current_start=$(fm_herdr_lab_process_start "$launcher_pid") || return 1
  [ -n "$current_start" ] && [ "$current_start" = "$launcher_start" ] || return 1
  current_start=$(fm_herdr_lab_process_start "$viewer_pid") || return 1
  [ -n "$current_start" ] && [ "$current_start" = "$viewer_start" ] || return 1
  parent_pid=$(fm_herdr_lab_process_parent "$viewer_pid") || return 1
  [ "$parent_pid" = "$launcher_pid" ] || return 1
  printf '%s %s' "$launcher_pid" "$viewer_pid"
}

fm_herdr_lab_viewer_owned_pid() { # <session> <launcher|viewer>
  local pair
  pair=$(fm_herdr_lab_viewer_owned_pair "$1") || return 1
  case "$2" in
    launcher) printf '%s' "${pair%% *}" ;;
    viewer) printf '%s' "${pair#* }" ;;
    *) return 1 ;;
  esac
}

fm_herdr_lab_viewer_signal() { # <session> <launcher|viewer> <signal>
  local pid
  pid=$(fm_herdr_lab_viewer_owned_pid "$1" "$2") || return 0
  kill "-$3" "$pid" 2>/dev/null || true
}

# True while this lab owns a viewer process that is still running.
fm_herdr_lab_viewer_owned_alive() { # <session>
  fm_herdr_lab_viewer_owned_pair "$1" >/dev/null
}

fm_herdr_lab_viewer_session_stopped_or_absent() { # <session>
  local sessions running
  sessions=$(fm_herdr_lab_session_list "$1" 2>/dev/null) || return 1
  running=$(printf '%s' "$sessions" | jq -r --arg name "$1" \
    '[.sessions[]? | select(.name == $name) | .running] | if length == 0 then "absent" elif length == 1 then .[0] else "ambiguous" end' \
    2>/dev/null) || return 1
  [ "$running" = false ] || [ "$running" = absent ]
}

fm_herdr_lab_viewer_start() { # <session>
  local name=$1 record log launcher launcher_pid waited attempt reason pid interrupt_traps=0 timeout=$fm_herdr_lab_viewer_timeout_seconds
  fm_herdr_lab_validate_name "$name" || return 1
  command -v herdr >/dev/null 2>&1 || { fm_herdr_lab_error "herdr is required"; return 1; }
  command -v jq >/dev/null 2>&1 || { fm_herdr_lab_error "jq is required"; return 1; }
  command -v python3 >/dev/null 2>&1 || { fm_herdr_lab_error "python3 is required for the lab viewer"; return 1; }

  [ -f "$(fm_herdr_lab_tripwire_path "$name")" ] || {
    fm_herdr_lab_error "missing fleet-state tripwire for '$name'; refusing to attach a viewer to a session this lab does not own"
    return 1
  }
  fm_herdr_lab_refuse_if_default "$name" || return 1

  record=$(fm_herdr_lab_viewer_record_path "$name")
  if fm_herdr_lab_viewer_owned_alive "$name"; then
    fm_herdr_lab_error "a lab viewer is already attached to '$name'; stop it before starting another"
    return 1
  fi
  rm -f "$record"

  launcher=$(fm_herdr_lab_viewer_launcher_path)
  [ -f "$launcher" ] || { fm_herdr_lab_error "missing viewer launcher at $launcher"; return 1; }
  log=$(fm_herdr_lab_viewer_log_path "$name")
  mkdir -p "$(fm_herdr_lab_state_dir)" || return 1
  launcher_pid=
  if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    interrupt_traps=1
    trap 'trap - INT TERM; [ -z "${launcher_pid:-}" ] || fm_herdr_lab_cancel_viewer_launcher "$launcher_pid"; exit 130' INT
    trap 'trap - INT TERM; [ -z "${launcher_pid:-}" ] || fm_herdr_lab_cancel_viewer_launcher "$launcher_pid"; exit 143' TERM
  fi
  nohup python3 "$launcher" "$name" "$record" >"$log" 2>&1 &
  # shellcheck disable=SC2031 # The current shell started this background job.
  launcher_pid=$!

  waited=0
  attempt=$((timeout * 5))
  while [ "$waited" -lt "$attempt" ]; do
    reason=$(fm_herdr_lab_viewer_reason "$name") || reason=
    if [ "$reason" = cleared ]; then
      pid=$(fm_herdr_lab_viewer_owned_pid "$name" viewer) || pid=
      if [ -n "$pid" ]; then
        [ "$interrupt_traps" = 0 ] || trap - INT TERM
        disown "$launcher_pid" 2>/dev/null || true
        printf 'viewer attached to %s (pid %s)\n' "$name" "$pid"
        return 0
      fi
    fi
    sleep 0.2
    waited=$((waited + 1))
  done
  fm_herdr_lab_cancel_viewer_launcher "$launcher_pid"
  [ "$interrupt_traps" = 0 ] || trap - INT TERM
  fm_herdr_lab_error "lab viewer did not become the foreground client of '$name' within $timeout seconds (last reason: ${reason:-<unreadable>})"
  [ ! -s "$log" ] || fm_herdr_lab_error "viewer log: $(tail -n 5 "$log" | tr '\n' ' ')"
  fm_herdr_lab_viewer_stop "$name" >/dev/null 2>&1 || true
  return 1
}

fm_herdr_lab_viewer_stop() { # <session>
  local name=$1 record log role waited attempt reason timeout=$fm_herdr_lab_viewer_timeout_seconds
  fm_herdr_lab_validate_name "$name" || return 1
  record=$(fm_herdr_lab_viewer_record_path "$name")
  log=$(fm_herdr_lab_viewer_log_path "$name")
  # An absent record means this lab owns no viewer. Any client attached in that
  # case belongs to someone else and must never be signalled from here.
  [ -f "$record" ] || return 0

  for role in viewer launcher; do
    fm_herdr_lab_viewer_signal "$name" "$role" TERM
  done
  waited=0
  while fm_herdr_lab_viewer_owned_alive "$name" && [ "$waited" -lt 50 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  for role in viewer launcher; do
    fm_herdr_lab_viewer_signal "$name" "$role" KILL
  done

  waited=0
  attempt=$((timeout * 5))
  while [ "$waited" -lt "$attempt" ]; do
    reason=$(fm_herdr_lab_viewer_reason "$name") || reason=
    if [ "$reason" = no_foreground_client ] \
      || { [ -z "$reason" ] && fm_herdr_lab_viewer_session_stopped_or_absent "$name"; }; then
      rm -f "$record" "$log"
      return 0
    fi
    sleep 0.2
    waited=$((waited + 1))
  done
  fm_herdr_lab_error "lab viewer for '$name' did not detach within $timeout seconds (last reason: ${reason:-<unreadable>})"
  return 1
}

fm_herdr_lab_viewer() { # <start|stop> <session>
  case "${1:-}" in
    start) fm_herdr_lab_viewer_start "$2" ;;
    stop) fm_herdr_lab_viewer_stop "$2" ;;
    *)
      fm_herdr_lab_error "viewer takes 'start' or 'stop'"
      return 2
      ;;
  esac
}

fm_herdr_lab_cancel_viewer_launcher() { # <pid>
  local pid=$1 attempt=0 max_attempts=$((fm_herdr_lab_viewer_launcher_grace_seconds * 10))
  if kill -0 "$pid" 2>/dev/null; then
    kill -TERM "$pid" 2>/dev/null || true
    while kill -0 "$pid" 2>/dev/null && [ "$attempt" -lt "$max_attempts" ]; do
      sleep 0.1
      attempt=$((attempt + 1))
    done
    if kill -0 "$pid" 2>/dev/null; then
      kill -KILL "$pid" 2>/dev/null || true
    fi
  fi
  wait "$pid" 2>/dev/null || true
}

fm_herdr_lab_cancel_provision() { # <pid>
  local pid=$1 attempt=0
  if kill -0 "$pid" 2>/dev/null; then
    kill -TERM "$pid" 2>/dev/null || true
    while kill -0 "$pid" 2>/dev/null && [ "$attempt" -lt 10 ]; do
      sleep 0.1
      attempt=$((attempt + 1))
    done
    if kill -0 "$pid" 2>/dev/null; then
      kill -KILL "$pid" 2>/dev/null || true
    fi
  fi
  wait "$pid" 2>/dev/null || true
}

fm_herdr_lab_provision() { # <session>
  local name=$1 sessions tripwire running attempt server_pid max_attempts timeout_seconds
  local current_fleet_before=
  fm_herdr_lab_validate_name "$name" || return 1
  command -v herdr >/dev/null 2>&1 || { fm_herdr_lab_error "herdr is required"; return 1; }
  command -v jq >/dev/null 2>&1 || { fm_herdr_lab_error "jq is required"; return 1; }

  sessions=$(fm_herdr_lab_session_list "$name" 2>/dev/null) || {
    fm_herdr_lab_error "cannot list Herdr sessions before provisioning '$name'"
    return 1
  }
  if printf '%s' "$sessions" | jq -e --arg name "$name" '.sessions[]? | select(.name == $name)' >/dev/null 2>&1; then
    tripwire=$(fm_herdr_lab_tripwire_path "$name")
    [ -f "$tripwire" ] || {
      fm_herdr_lab_error "missing fleet-state tripwire for existing session '$name'; refusing to adopt it"
      return 1
    }
    current_fleet_before=$(fm_herdr_lab_check_tripwire "$name" "$sessions") || return 1
    fm_herdr_lab_refuse_if_default "$name" "$current_fleet_before" || return 1
    running=$(printf '%s' "$sessions" | jq -r --arg name "$name" \
      '.sessions[]? | select(.name == $name) | .running' 2>/dev/null)
    [ "$running" = false ] || {
      fm_herdr_lab_error "session '$name' is not stopped; refusing to re-provision it"
      return 1
    }
  else
    fm_herdr_lab_prepare "$name" || return 1
  fi
  # Keep the actual launcher PID, so cancellation cannot kill only a waiting
  # wrapper and leave the real launcher to create the session after teardown.
  (
    export HERDR_SESSION="$name"
    exec herdr server --session "$name"
  ) >/dev/null 2>&1 &
  # shellcheck disable=SC2031 # The current shell started this background job.
  server_pid=$!
  attempt=0
  max_attempts=300
  timeout_seconds=60
  while [ "$attempt" -lt "$max_attempts" ]; do
    running=$(fm_herdr_lab_cli "$name" status --json 2>/dev/null | jq -r '.server.running // false' 2>/dev/null) || running=false
    if [ "$running" = true ]; then
      fm_herdr_lab_refuse_if_default "$name" "$current_fleet_before" || {
        fm_herdr_lab_cancel_provision "$server_pid"
        return 1
      }
      return 0
    fi
    sleep 0.2
    attempt=$((attempt + 1))
  done
  fm_herdr_lab_cancel_provision "$server_pid"
  fm_herdr_lab_error "lab session '$name' did not report running within $timeout_seconds seconds"
  return 1
}

fm_herdr_lab_check_tripwire() { # <session> <session-list-json> [expected-current-fleet-state]
  local name=$1 sessions=$2 expected_current=${3:-}
  local tripwire before after recorded_fleet current_fleet current_state
  tripwire=$(fm_herdr_lab_tripwire_path "$name")
  [ -f "$tripwire" ] || {
    fm_herdr_lab_error "missing fleet-state tripwire for '$name'; refusing unverified teardown"
    return 1
  }
  before=$(cat "$tripwire") || return 1
  recorded_fleet=$(printf '%s' "$before" | jq -ers '
    select(length == 1) | .[0].name | strings | select(length > 0)
  ' 2>/dev/null) || {
    fm_herdr_lab_error "invalid fleet-state tripwire for '$name'"
    return 1
  }
  after=$(fm_herdr_lab_fleet_state "$name" "$sessions" "$recorded_fleet") || return 1
  [ "$before" = "$after" ] || {
    fm_herdr_lab_error "FLEET-STATE TRIPWIRE FAILED: fleet session changed during lab work"
    fm_herdr_lab_error "before: $before"
    fm_herdr_lab_error "after:  $after"
    return 1
  }

  current_fleet=$(fm_herdr_lab_fleet_session) || return 1
  current_state=$after
  if [ "$current_fleet" != "$recorded_fleet" ]; then
    current_state=$(fm_herdr_lab_fleet_state "$name" "$sessions" "$current_fleet") || return 1
  fi
  if [ -n "$expected_current" ] && [ "$expected_current" != "$current_state" ]; then
    fm_herdr_lab_error "FLEET-STATE TRIPWIRE FAILED: current fleet session changed during lab work"
    return 1
  fi
  printf '%s\n' "$current_state"
}

fm_herdr_lab_verify_tripwire() { # <session> <session-list-json> [expected-current-fleet-state]
  local name=$1 tripwire
  fm_herdr_lab_check_tripwire "$@" >/dev/null || return 1
  tripwire=$(fm_herdr_lab_tripwire_path "$name")
  rm -f "$tripwire"
}

fm_herdr_lab_stop() { # <session>
  local name=$1 tripwire
  fm_herdr_lab_validate_name "$name" || return 1
  tripwire=$(fm_herdr_lab_tripwire_path "$name")
  [ -f "$tripwire" ] || {
    fm_herdr_lab_error "missing fleet-state tripwire for '$name'; refusing stop"
    return 1
  }
  fm_herdr_lab_refuse_if_default "$name" || return 1
  fm_herdr_lab_raw "$name" session stop "$name" --json
}

fm_herdr_lab_teardown() { # <session>
  local name=$1 tripwire sessions current_fleet_before delete_status=0
  fm_herdr_lab_validate_name "$name" || return 1
  tripwire=$(fm_herdr_lab_tripwire_path "$name")
  [ -f "$tripwire" ] || {
    fm_herdr_lab_error "missing fleet-state tripwire for '$name'; refusing destructive calls"
    return 1
  }
  fm_herdr_lab_viewer_stop "$name" || {
    fm_herdr_lab_error "refusing teardown of '$name' while this lab's viewer is still attached"
    return 1
  }
  sessions=$(fm_herdr_lab_session_list "$name" 2>/dev/null) || {
    fm_herdr_lab_error "cannot list Herdr sessions before teardown"
    return 1
  }
  if ! printf '%s' "$sessions" | jq -e --arg name "$name" '.sessions[]? | select(.name == $name)' >/dev/null 2>&1; then
    fm_herdr_lab_verify_tripwire "$name" "$sessions"
    return
  fi
  current_fleet_before=$(fm_herdr_lab_check_tripwire "$name" "$sessions") || return 1
  fm_herdr_lab_refuse_if_default "$name" "$current_fleet_before" || return 1
  fm_herdr_lab_raw "$name" session stop "$name" --json >/dev/null 2>&1 || true
  sleep 0.5
  fm_herdr_lab_refuse_if_default "$name" "$current_fleet_before" || return 1
  fm_herdr_lab_raw "$name" session delete "$name" --json >/dev/null 2>&1 || delete_status=$?
  sessions=$(fm_herdr_lab_session_list "$name" 2>/dev/null) || {
    fm_herdr_lab_error "cannot confirm removal of lab session '$name' after teardown"
    return 1
  }
  if printf '%s' "$sessions" | jq -e --arg name "$name" '.sessions[]? | select(.name == $name)' >/dev/null 2>&1; then
    if [ "$delete_status" -ne 0 ]; then
      fm_herdr_lab_error "session delete failed for '$name' and the lab session remains"
    else
      fm_herdr_lab_error "lab session '$name' remains after teardown"
    fi
    return 1
  fi
  fm_herdr_lab_verify_tripwire "$name" "$sessions" "$current_fleet_before"
}

fm_herdr_lab_name() { # <label>
  local label=${1:-lab}
  label=$(printf '%s' "$label" | tr -cd 'a-zA-Z0-9_-' | sed 's/^[^a-zA-Z0-9]*//; s/-*$//')
  [ -n "$label" ] || label=lab
  label=${label:0:16}
  label=${label%-}
  [ -n "$label" ] || label=lab
  printf 'fm-lab-%s-%s-%s\n' "$label" "$$" "$RANDOM"
}

fm_herdr_lab_usage() {
  sed -n '2,/^set -u/p' "${BASH_SOURCE[0]}" | sed '$d;s/^# \{0,1\}//'
}

fm_herdr_lab_main() {
  local command=${1:-}
  case "$command" in
    name)
      [ "$#" -eq 2 ] || { fm_herdr_lab_usage >&2; return 2; }
      fm_herdr_lab_name "$2"
      ;;
    prepare)
      [ "$#" -eq 2 ] || { fm_herdr_lab_usage >&2; return 2; }
      fm_herdr_lab_prepare "$2"
      ;;
    provision)
      [ "$#" -eq 2 ] || { fm_herdr_lab_usage >&2; return 2; }
      fm_herdr_lab_provision "$2"
      ;;
    recover)
      [ "$#" -eq 2 ] || { fm_herdr_lab_usage >&2; return 2; }
      fm_herdr_lab_recover "$2"
      ;;
    run)
      [ "$#" -ge 3 ] || { fm_herdr_lab_usage >&2; return 2; }
      shift
      fm_herdr_lab_cli "$@"
      ;;
    viewer)
      [ "$#" -eq 3 ] || { fm_herdr_lab_usage >&2; return 2; }
      fm_herdr_lab_viewer "$2" "$3"
      ;;
    stop)
      [ "$#" -eq 2 ] || { fm_herdr_lab_usage >&2; return 2; }
      fm_herdr_lab_stop "$2"
      ;;
    teardown)
      [ "$#" -eq 2 ] || { fm_herdr_lab_usage >&2; return 2; }
      fm_herdr_lab_teardown "$2"
      ;;
    -h|--help|help)
      fm_herdr_lab_usage
      ;;
    *)
      fm_herdr_lab_usage >&2
      return 2
      ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -e
  fm_herdr_lab_main "$@"
fi
