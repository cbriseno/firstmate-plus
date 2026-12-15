#!/usr/bin/env bash
# shellcheck source=bin/fm-hook-checkout-lib.sh # A conflicted task checkout stands down first.
. "${BASH_SOURCE[0]%/*}/fm-hook-checkout-lib.sh" 2>/dev/null && fm_hook_conflicted_task_checkout && exit 0
# One PreToolUse review for the cd-guard, watcher-arm and primary-write seatbelts.
#
# Claude and Codex used to run bin/fm-arm-pretool-check.sh,
# bin/fm-cd-pretool-check.sh and bin/fm-primary-write-pretool-check.sh as three
# separate hooks, each starting a shell and most starting jq, git and Node, for
# every tool action (~0.9 s p50 per action on a loaded host). This entry reads
# the payload once and runs a seatbelt only when the
# action can touch what it protects; the three scripts stay the sole owners of
# every decision and of the deny output. See docs/pretool-check.md.
#
# Usage: <PreToolUse JSON on stdin> | bin/fm-pretool-check.sh [--claude]
#
# Exit/output contract: exactly that of the seatbelt that denied (exit 2 with
# its stderr object, and its stdout object unless --claude). Otherwise exit 0,
# with context if the owning primary has unclaimed wakes. A payload this entry
# cannot decode (unicode escapes, an unknown shape, an oversized command) is never skipped:
# it runs every seatbelt that applies to its tool, as the three hooks did.
set -u
SCRIPT_DIR=${BASH_SOURCE[0]%/*}
PW_ON=0
PW_WAKE=()
STAGE='' BELT_MS='' WAKE_MS=''
pretool_clock() {
  if [ -n "${EPOCHREALTIME:-}" ]; then
    HOOK_NOW=$(( ${EPOCHREALTIME//[.,]/} / 1000 ))
  else
    HOOK_NOW=$((SECONDS * 1000))
  fi
}

pretool_stage() {
  [ "${FM_DIAGNOSTICS:-1}" != 0 ] || return 0
  pretool_clock
  case "$STAGE" in
    seatbelts) BELT_MS=$((HOOK_NOW - STAGE_START)) ;;
    wake-context) WAKE_MS=$((HOOK_NOW - STAGE_START)) ;;
  esac
  STAGE=$1 STAGE_START=$HOOK_NOW
}

# shellcheck disable=SC2329 # Started in the background by the EXIT handler.
pretool_report() {
  # One slot per user across homes. Admit on local /tmp before starting any
  # watchdog or touching the diagnostic sink. A busy or unusable slot drops
  # the sample. Keep the kernel lock through the watchdog and reporter so it
  # clears at exit without stale-lock cleanup.
  # shellcheck disable=SC2016 # Expanded by the detached Bash.
  exec python3 -I -S - "$BASH" -c '
    # shellcheck source=bin/fm-timeout-lib.sh
    . "${1%/*}/fm-timeout-lib.sh" || exit 0
    FM_EXEC_TIMED_OWNER_PID=none fm_exec_timed 5 1 "$1" pretool "${@:2}"
  ' _ "$SCRIPT_DIR/fm-diag.sh" "$@" <<'PY'
import fcntl
import os
import stat
import sys

directory = "/tmp"
if os.environ.get("FM_TEST_SEAM") == "1":
    directory = os.environ.get("FM_PRETOOL_DIAG_LOCK_DIR", directory)
uid = os.geteuid()
path = os.path.join(directory, f"firstmate-pretool-diag-{uid}.lock")
try:
    fd = os.open(path, os.O_CREAT | os.O_RDWR | os.O_NONBLOCK | os.O_NOFOLLOW, 0o600)
    info = os.fstat(fd)
    if info.st_uid != uid or not stat.S_ISREG(info.st_mode):
        sys.exit(0)
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    os.set_inheritable(fd, True)
    os.execv(sys.argv[1], sys.argv[1:])
except OSError:
    pass
PY
}

# shellcheck disable=SC2329 # Invoked by the EXIT trap below.
pretool_exit() {
  local rc=$? role=primary
  pretool_stage ''
  [ -z "${FM_WORKER_PROCESS_SCOPE:-}" ] || role=worker
  # The reporter owns all sink and identity I/O. Close the hook's three
  # streams before starting it so a blocked reporter cannot hold the reply.
  pretool_report "$$" "$PPID" "$role" "$rc" "$((HOOK_NOW - HOOK_START))" "$BELT_MS" "$WAKE_MS" \
    "${ROOT:-$SCRIPT_DIR/..}" '' "${PW_WAKE[@]+"${PW_WAKE[@]}"}" \
    </dev/null >/dev/null 2>&1 &
}

if [ "${FM_DIAGNOSTICS:-1}" != 0 ]; then
  pretool_clock; HOOK_START=$HOOK_NOW
  trap pretool_exit EXIT
  [ -z "${EPOCHREALTIME:-}" ] || PW_ON=1
fi

ARGS=() CLAUDE_HOOK=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --claude) ARGS+=(--claude); CLAUDE_HOOK=1; shift ;;
    -h|--help) sed -n '4,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//' ; exit 0 ;;
    *) echo "error: unknown argument: $1" >&2; exit 2 ;;
  esac
done

IFS= read -r -d '' PAYLOAD || true
[ -n "$PAYLOAD" ] || exit 0

retirement_state=${FM_STATE_OVERRIDE:-${FM_HOME:-${FM_ROOT_OVERRIDE:-$SCRIPT_DIR/..}}/state}
if compgen -G "$retirement_state/.lock-retired.*" >/dev/null; then
  # shellcheck source=bin/fm-session-lock-lib.sh
  . "$SCRIPT_DIR/fm-session-lock-lib.sh"
  if fm_session_lock_retired "$retirement_state" >/dev/null; then
    reason='This outgoing primary transferred its lock. Leave the successor in control.'
    printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny"},"systemMessage":"%s"}\n' "$reason" >&2
    [ -n "${ARGS[0]:-}" ] || printf '{"decision":"deny","reason":"%s"}\n' "$reason"
    exit 2
  fi
fi
# shellcheck source=bin/fm-pretool-prefilter-lib.sh
. "$SCRIPT_DIR/fm-pretool-prefilter-lib.sh"

# Decode the JSON string value that follows the key $1 into DECODED. Returns 1
# on anything other than plain text and the escapes below, so the caller
# delegates instead of guessing.
json_string_after() {  # <key>
  local rest=${PAYLOAD#*\""$1"\":\"} chunk esc
  [ "$rest" != "$PAYLOAD" ] || return 1
  DECODED=''
  while :; do
    chunk=${rest%%[\"\\]*}
    [ "$chunk" != "$rest" ] || return 1
    DECODED+=$chunk
    rest=${rest:${#chunk}}
    [ "${rest:0:1}" != '"' ] || return 0
    esc=${rest:1:1}
    rest=${rest:2}
    case "$esc" in
      n) DECODED+=$'\n' ;;
      r) DECODED+=$'\r' ;;
      t) DECODED+=$'\t' ;;
      b|f) DECODED+=' ' ;;
      '"'|\\|/) DECODED+=$esc ;;
      *) return 1 ;;
    esac
  done
}

pretool_stage seatbelts

# Run one seatbelt on the payload; its deny (exit 2) ends this hook unchanged.
PW_BELTS=''
run_seatbelt() {  # <script>
  local rc=0
  case "$1" in
    fm-arm-*) PW_BELTS+=a ;;
    fm-cd-*) PW_BELTS+=c ;;
    *) PW_BELTS+=w ;;
  esac
  FM_DIAGNOSTICS=0 "$SCRIPT_DIR/$1" "${ARGS[@]+"${ARGS[@]}"}" <<<"$PAYLOAD" || rc=$?
  [ "$rc" -ne 2 ] || exit 2
}

# Removing a prefix per escape repeatedly copies the rest of the action.
# Keep small actions in the shell and decode larger ones in one pass. Read
# both complete fields before trusting either. No payload goes into argv
# or diagnostics. The checks always receive the original bytes.
large_action() {
  local name command LC_ALL=C
  {
    IFS= read -r -d '' name || return 1
    IFS= read -r -d '' command || return 1
  } < <(python3 -I -S -c '
import json, sys
def unique(items):
    value = dict(items)
    if len(items) != len(value):
        raise ValueError()
    return value
raw = sys.stdin.buffer.read()
event = json.loads(raw, object_pairs_hook=unique)
name = event["tool_name"]
command = ""
if name == "Bash":
    data, = [event[k] for k in ("tool_input", "toolInput") if k in event]
    command = "@undecodable" if b"\\u" in raw else data["command"]
if (not isinstance(name, str) or not isinstance(command, str)
        or "\0" in name or "\0" in command):
    raise ValueError()
sys.stdout.buffer.write(name.encode() + b"\0" + command.encode() + b"\0")
' 2>/dev/null <<< "$PAYLOAD")
  TOOL=$name
  CMD=$command
}

TOOL='' CMD=''
if [ "${#PAYLOAD}" -le 1024 ]; then
  json_string_after tool_name && TOOL=$DECODED
elif [ "${#PAYLOAD}" -le 65536 ]; then
  large_action || TOOL=''
fi
case "$TOOL" in
  Bash|apply_patch|Read|Edit|MultiEdit|Write|NotebookEdit) ;;
  '') # undecodable: run every seatbelt, as the three separate hooks did
    run_seatbelt fm-arm-pretool-check.sh
    run_seatbelt fm-cd-pretool-check.sh
    run_seatbelt fm-primary-write-pretool-check.sh
    exit 0 ;;
  *) exit 0 ;;
esac

# Capture only builtin timing values. The detached reporter owns log I/O
# and checkout identification, and no notice content goes into diagnostics.
pw_now() {  # PW_NOW: microseconds
  PW_NOW=${EPOCHREALTIME//[.,]/}
}

pw_begin() {
  pw_now; PW_START=$PW_NOW PW_LAST=$PW_NOW
  PW_STEPS=() PW_RESULT=quiet
  pw_now; PW_OBS=$((PW_NOW - PW_START))
}

pw_mark() {  # <step>: close the step that ended now
  [ "$PW_ON" = 1 ] || return 0
  local at
  pw_now; at=$PW_NOW
  PW_STEPS+=("$1_ms=$(( (at - PW_LAST) / 1000 ))")
  PW_LAST=$at
  pw_now; PW_OBS=$((PW_OBS + PW_NOW - at))
}

pw_finish() {
  [ "$PW_ON" = 1 ] || return 0
  local end
  pw_now; end=$PW_NOW
  PW_WAKE=(result="$PW_RESULT" ms="$(( (end - PW_START) / 1000 ))"
    belts="${PW_BELTS:-none}" "${PW_STEPS[@]}")
  pw_now
  PW_WAKE+=(obs_us="$((PW_OBS + PW_NOW - end))")
}

# Read the watcher's current projection or the native relay Stop marker.
# The ownership proof keeps another session from seeing the lock owner's rows.
read_wake_context() {  # <state> <notice> <relay>
  local wake_state=$1 notice=$2 relay=$3 turn=$1/.primary-turn input=$1/.primary-relay-input
  local started turn_owner identity owner='' due='' pending='' now failed_owner=''
  IFS= read -r owner < "$wake_state/.lock" || return 0
  # shellcheck source=bin/fm-session-lock-lib.sh
  . "$SCRIPT_DIR/fm-session-lock-lib.sh"
  if ! fm_session_lock_owned_by_self "$wake_state" "$owner"; then
    pw_mark owner
    PW_RESULT=not-owner
    return 0
  fi
  pw_mark owner
  if [ -s "$wake_state/.relay-due" ]; then
    IFS= read -r due < "$wake_state/.relay-due" || :
  fi
  if [ "$due" != "$owner" ] && [ -s "$relay" ] && [ -s "$input" ] && [ ! "$input" -nt "$relay" ]; then
    IFS=$'\t' read -r started turn_owner identity _ < "$input" || return 0
    if [ "$turn_owner" = "$owner" ] &&
      IFS= read -r due < "$relay" && [ "$due" = "$started"$'\t'"$owner"$'\t'"$identity" ]; then
      due=$owner
    fi
  fi
  # A failed automatic Codex relay must let the owner drain its repair notice.
  if [ "$CLAUDE_HOOK" = 0 ] && [ -f "$wake_state/.primary-relay-auto.notice" ]; then
    IFS=' ' read -r failed_owner _ < "$wake_state/.primary-relay-auto.notice" || :
  fi
  pw_mark relay
  if [ "$due" = "$owner" ] && [ "$failed_owner" != "$owner" ]; then
    PW_RESULT='relay-due'
    if [ "$CLAUDE_HOOK" = 1 ]; then
      printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":"Your context crossed the relay threshold: run the relay skill now, before any notice or other work. The successor handles the pending notices; do not drain them first."}}'
    else
      printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":"Your context crossed the relay threshold: end this turn now, before any notice or other work. Firstmate relays this session automatically when the turn ends; it needs no authorization or command. The successor handles the pending notices; do not drain them first."}}'
    fi
    return 0
  fi
  [ -s "$wake_state/.wake-queue" ] && [ -s "$notice" ] && [ -s "$turn" ] || return 0
  IFS=$'\t' read -r _ _ turn_owner identity < "$turn" || return 0
  [ "$turn_owner" = "$owner" ] || return 0
  IFS=$'\t' read -r pending due < "$notice" || return 0
  [ "$due" = "$owner"$'\t'"$identity" ] || return 0
  case "$pending" in ''|*[!0-9]*) return 0 ;; esac
  now=${EPOCHSECONDS:-$(date +%s)} || return 0
  [ "$now" -ge "$pending" ] && [ "$((now - pending))" -lt 60 ] || return 0
  local control_file
  for control_file in .wake-queue .main-eligible-rows .branch-eligible-rows .branch-eligible-owner .pause-general; do
    [ ! "$wake_state/$control_file" -nt "$notice" ] || return 0
  done
  pw_mark elig
  PW_RESULT=pending
  printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":"Firstmate has pending notices. Run bin/fm-wake-drain.sh at the next tool call, handle the notices, then acknowledge the handled rows."}}'
}

give_wake_context() {
  local wake_state=${FM_STATE_OVERRIDE:-${FM_HOME:-$ROOT}/state} notice relay
  [ "$PRIMARY" -eq 1 ] && [ "${FM_SUPERVISION_ACTOR:-main}" = main ] \
    && [ -s "$wake_state/.lock" ] || return 0
  notice=$wake_state/.primary-wake-reminder
  relay=$wake_state/.primary-relay-reminder
  [ -s "$notice" ] || [ -s "$relay" ] || [ -s "$wake_state/.relay-due" ] || return 0
  [ "$PW_ON" != 1 ] || pw_begin
  read_wake_context "$wake_state" "$notice" "$relay"
  pw_finish
}

# The cd and write seatbelts act only in a genuine primary home: a plain
# checkout, or a marked secondmate home. A linked task worktree - the shape every
# crewmate gets - is inert for both, so a plain `.git` file naming a worktree
# gitdir skips them without starting git. The arm seatbelt has no home scope.
ROOT=${FM_ROOT_OVERRIDE:-$SCRIPT_DIR/..}
PRIMARY=1
if [ -f "$ROOT/.git" ] && [ ! -e "$ROOT/.fm-secondmate-home" ]; then
  gitdir=''
  IFS= read -r gitdir < "$ROOT/.git" 2>/dev/null || true
  case "$gitdir" in gitdir:*/worktrees/*) PRIMARY=0 ;; esac
fi

if [ "$TOOL" = Bash ] && [ "${#PAYLOAD}" -le 1024 ]; then
  if json_string_after command; then CMD=$DECODED; else CMD='@undecodable'; fi
fi

case "$TOOL" in
  Bash)
    if [ "$CMD" = '@undecodable' ]; then
      run_seatbelt fm-arm-pretool-check.sh
      [ "$PRIMARY" -eq 0 ] || { run_seatbelt fm-cd-pretool-check.sh; run_seatbelt fm-primary-write-pretool-check.sh; }
    else
      [ -n "$CMD" ] || exit 0
      ! fm_prefilter_arm_may_match "$CMD" || run_seatbelt fm-arm-pretool-check.sh
      if [ "$PRIMARY" -eq 1 ]; then
        ! fm_prefilter_cd_may_match "$CMD" || run_seatbelt fm-cd-pretool-check.sh
        ! fm_prefilter_write_may_match "$CMD" || run_seatbelt fm-primary-write-pretool-check.sh
      fi
    fi
    ;;
  *)
    # apply_patch and the file tools reach only the write seatbelt.
    [ "$PRIMARY" -eq 1 ] && run_seatbelt fm-primary-write-pretool-check.sh
    ;;
esac
case "$TOOL:$CMD" in
  Bash:*fm-wake-drain.sh*) ;;
  Bash:*) pretool_stage wake-context; give_wake_context ;;
esac
exit 0
