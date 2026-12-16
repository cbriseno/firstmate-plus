#!/usr/bin/env bash
# fm-control.sh - the CONTROL PLANE for a firstmate-owned agent: allowlisted
# lifecycle verbs addressed to an exact task id.
#
# Usage: fm-control.sh <task-id> interrupt
#        fm-control.sh <task-id> exit
#        fm-control.sh <task-id> park [--when-idle]
#        fm-control.sh <task-id> resume [--harness <chosen>] [--model <name>] [--effort <level>]
#        fm-control.sh <task-id> resume --record-for <spawn-gen> --harness <chosen> --model <name> --effort <level>
#        fm-control.sh <task-id> relaunch [--harness <name>] [--model <name>]
#                                         [--effort <level>]
#                                         (--note <text> | --note-file <path>) [--if-dead]
#        fm-control.sh <task-id> relaunch --relay-generation <busy-gen>
#                                         [--harness <name>] [--model <name>] [--effort <level>]
#
# park requires a declared wait, or for a manual park open backlog blockers, and
# an idle agent; saves metadata, progress and
# wait in state/<id>.parked and data/<id>/park-note.md, then stops and closes
# only its endpoint. --when-idle, for an automatic caller no supervisor
# watches, refuses (retryably) unless the agent reads positively idle; a
# relaunch's unconfirmed seed or an unknown activity is never stopped. resume reuses the native chat from sessions.jsonl when
# readable, otherwise reports the reason and relaunches with that saved note.
# An archived worktree is restored before launch. A capacity wait, including
# a resource governor deferral, exits 75 and retains the request alongside
# the parked record.
# A changed usage-policy harness resumes with the current verified adapter.
# After recording the answer, Firstmate passes its chosen profile explicitly.
# Same-harness choices reuse the chat; a takeover uses the saved progress note.
# Mixed dispatch profiles require Firstmate to resolve the policy and choice.
# Failed resume retains the parked record and all pending inbox messages.
# --record-for saves an explicit choice for a later ordinary resume. It
# never interrupts work, starts an agent, reserves a lane or clears a wait.
# An automatic relay reads its generation's handoff from task data. If native
# work controls require plan alignment, it opens a checked action for this
# home's primary and parks the idle worker under the same lifecycle lock.
#
# Why this exists, and how it differs from fm-send.sh. bin/fm-send.sh is the
# DATA plane: conversational text for the agent to read, always routing-marked
# for a kind=secondmate target so the reply returns through the status path.
# That marking is right for a message and wrong for a lifecycle command - a
# marked "/quit" arrives as ordinary chat the agent reasons ABOUT instead of
# executing. This script is the control plane: semantic process control with a
# closed verb list, per-harness mechanics owned by an executable adapter
# (bin/fm-control-lib.sh) rather than improvised in agent prose, and a verified
# postcondition for every action. There is deliberately NO arbitrary-text and
# NO generic raw-key entry point here; fm-send remains the only way to send an
# agent something to read.
#
#   interrupt  Deliver the harness's verified interrupt sequence. The agent
#              keeps running. Postcondition: delivery succeeded, the endpoint
#              still exists, and the agent is still alive where the backend can
#              classify that. Cancellation is confirmed only from an adapter-
#              owned acknowledgement and otherwise reported unconfirmed. Busy
#              state is never rewritten as proof of the action.
#   exit       Stop the agent, preserving its terminal endpoint, worktree, and
#              every uncommitted change. Interrupts first when the task reads
#              busy, then submits the harness's exit command. Postcondition:
#              the backend's recovery-grade classifier reports the agent gone,
#              then fm-worker-processes.py reclaims its temporary processes.
#              Claude's background-work exit picker is cancelled with its own
#              Esc and exits 75 (exit-deferred): the agent and tasks keep
#              running, and relaunch rolls back the same way.
#              A failed stop prints the endpoint's last visible rows.
#              Already-stopped is success (idempotent). An endpoint that reads
#              `missing` is put through the control plane's per-backend absence
#              proof (fm_control_endpoint_absence_verdict) before anything is
#              claimed about it, because `missing` also covers an endpoint that
#              is merely unreachable from this seat. That proof exists only on
#              HERDR, whose reads are scoped to the session the record names.
#              Proven gone reports `endpoint-gone` rather than
#              `already-stopped`, because the endpoint this verb normally
#              preserves did not survive; a pane that turns out to be there and
#              idle is the ordinary `already-stopped`; one whose agent is back
#              takes the ordinary interrupt-then-exit path. A tmux `missing`
#              ordinarily REFUSES: only deliberate parking saves its socket; a task record carries no socket identity for its
#              endpoint, so this verb cannot tell a destroyed window from one on
#              a tmux server it cannot address, and it will not claim a stop it
#              cannot see.
#   relaunch   Transactionally replace the running agent with a new one, in the
#              SAME worktree and a surviving, correctly placed endpoint,
#              on the same or a newly chosen
#              harness/model/effort - so switching harness is one ordinary use
#              of this verb. When the recorded endpoint is instead proven gone -
#              a Herdr pane or workspace destroyed in churn - the launch owner
#              re-creates one in that worktree, in the herdr session the record
#              names, and the task's record rebinds to it; that is how a task
#              whose terminal was destroyed is reclaimed by the home that owns
#              it, rather than being stranded with a parked approval nobody can
#              answer. Reclaim is HERDR-ONLY for the reason `exit` gives above:
#              a tmux `missing` cannot be proven absent from a task record, so
#              it refuses.
#              Placement restoration belongs to fm-spawn.sh --relaunch.
#              For a projected Herdr task, reserve the session's presentation
#              lock with a bounded wait before changing the brief or stopping
#              the worker; a lock still held by another relaunch exits 75
#              with a `deferred:` line and the worker untouched. The launch
#              half takes over that same reservation. A live projected worker
#              also requires a verified route before exit. An unavailable
#              route defers with exit 75 and leaves the worker running.
#              An explicit `default` model or effort clears that
#              axis for the replacement. With no explicit axis, a secondmate
#              re-resolves its durable config/secondmate-harness pin (harness
#              plus its optional model and effort tokens) exactly as any other
#              respawn does, while a ship or scout keeps the exact adapter
#              already recorded for it.
#              A prefixed raw-command basename cannot reconstruct its launch
#              command, so relaunch requires an explicit --harness for it.
#              A replacement Claude or Pi profile must also pass this home's
#              worker account pin (bin/fm-worker-account-lib.sh) here, so a pin
#              that no longer resolves or is signed out refuses before the old
#              agent stops.
#              The same pre-stop refusal applies to this home's worker tool
#              exclusions (bin/fm-exclude-tools-lib.sh): a malformed list, or a
#              replacement runtime that cannot hide the listed tools.
#              --note is required for a ship or scout, whose replacement
#              inherits the local copy but none of the conversation; a
#              secondmate reconciles its own home's records at startup, so its
#              standing charter is never rewritten.
#              Records a durable checkpoint and that note, exits the old agent,
#              then delegates the launch to its single owner,
#              bin/fm-spawn.sh --relaunch. A failure before publication keeps
#              the prior durable record in place and reports the concrete
#              state; it never leaves a half-transitioned task claiming to be
#              running.
#
# Teardown and discard are NOT verbs here and never will be. `exit` stops an
# agent and preserves everything else; removing a worktree, killing an
# endpoint for cleanup, or discarding work stays with bin/fm-teardown.sh, which owns the
# landed-work test.
#
# park/resume preserve waiting workers; relaunch starts a fresh conversation.
# The parking implementation lives in bin/fm-worker-parking-lib.sh.
#
# Targeting is EXACT: only a bare task id with a state/<id>.meta record in
# THIS home is accepted, and the record must pass the shared endpoint-identity
# validation (bin/fm-backend.sh's fm_backend_validate_task_endpoint). A legacy
# fm-<id> label, an explicit session:window endpoint, and a bare window name
# are all refused - a lifecycle command delivered to the wrong endpoint is far
# worse than a loud refusal.
#
# A remotely placed secondmate is refused by name: its agent runs on another
# host, so no postcondition this plane verifies could be read for it here.
#
# Fail-closed boundaries:
#   - An unverified harness, or a harness whose control mechanics are unknown,
#     is refused rather than guessed at.
#   - A backend that cannot deliver the harness's interrupt key is refused
#     if the backend cannot send that key.
#   - `exit` and `relaunch` require a backend with a recovery-grade agent-state
#     classifier (tmux, herdr), because without one the "the agent stopped"
#     postcondition cannot be proven.
#   - An ambiguous or unreadable endpoint state refuses; only a positively
#     classified state acts.
#   - A composer that visibly holds pending text refuses before an exit command
#     is typed, so existing text is preserved instead of being concatenated.
#
# Captain rule 27: interrupt, exit, park and relaunch refuse while the task's
# worker holds a live Lavish listener on a board it owns (the captain may be
# using it). Ask the captain, then rerun with FM_LAVISH_IN_USE_OK=1 to skip.
#
# Environment knobs (all bounded waits, seconds):
#   FM_CONTROL_POLL              poll interval for postcondition waits (0.5)
#   FM_CONTROL_SETTLE_WAIT       adapter acknowledgement wait after interrupt (5)
#   FM_CONTROL_ARM_WAIT          wait for an armed interrupt's rendered proof
#                                after the press gap (1.5)
#   FM_CONTROL_EXIT_WAIT         alive->dead wait after the exit command (30)
#   FM_CONTROL_LAUNCH_WAIT       dead->alive wait after a relaunch (90)
#   FM_CONTROL_EXIT_RETRIES      Enter retries for the exit command (3)
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"

usage() {
  # The whole leading comment block, ending at the first non-comment line.
  sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

# shellcheck source=bin/fm-gate-refuse-lib.sh
. "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
# Fail closed before any fleet mutation: a no-mistakes gate agent must never
# drive a crewmate's lifecycle (see bin/fm-gate-refuse-lib.sh).
fm_refuse_if_gate_agent

if [ -z "${FM_HOME+x}" ] || [ -z "${FM_HOME:-}" ]; then
  echo "error: FM_HOME is not set; fm-control refuses to resolve a task without an explicit firstmate home" >&2
  exit 1
fi
[ -d "$FM_HOME" ] || {
  echo "error: FM_HOME '$FM_HOME' is not a directory" >&2
  exit 1
}
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
[ -d "$STATE" ] || {
  echo "error: state dir '$STATE' is missing; fm-control cannot resolve tasks for FM_HOME '$FM_HOME'" >&2
  exit 1
}

# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$SCRIPT_DIR/fm-control-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-worker-account-lib.sh
. "$SCRIPT_DIR/fm-worker-account-lib.sh"
# shellcheck source=bin/fm-exclude-tools-lib.sh
. "$SCRIPT_DIR/fm-exclude-tools-lib.sh"

POLL=${FM_CONTROL_POLL:-0.5}
SETTLE_WAIT=${FM_CONTROL_SETTLE_WAIT:-5}
ARM_WAIT=${FM_CONTROL_ARM_WAIT:-1.5}
EXIT_WAIT=${FM_CONTROL_EXIT_WAIT:-30}
LAUNCH_WAIT=${FM_CONTROL_LAUNCH_WAIT:-90}
EXIT_RETRIES=${FM_CONTROL_EXIT_RETRIES:-3}

die() {  # <message>
  echo "error: $1" >&2
  exit 1
}

CONTROL_LOCK=
CONTROL_LOCK_HELD=0
CONTROL_ARCHIVE_PROJECT_LOCK=
CONTROL_ARCHIVE_RECLAIM=
CONTROL_REQUEST=("$@")
PAUSE_ORDER_LOCK=
RELAUNCH_ACTIVE=0
RELAUNCH_PHASE=start
RELAUNCH_PRESENTATION_LOCK=
RELAUNCH_HERDR_ROUTE=

release_relaunch_presentation() {
  [ -n "$RELAUNCH_PRESENTATION_LOCK" ] || return 0
  fm_lock_release "$RELAUNCH_PRESENTATION_LOCK" || return 1
  RELAUNCH_PRESENTATION_LOCK=
}

control_cleanup() {
  local status=$? released=1
  if [ "$RELAUNCH_ACTIVE" = 1 ] \
     && declare -F relaunch_rollback >/dev/null 2>&1; then
    relaunch_rollback "$status" || true
  fi
  release_relaunch_presentation || true
  if [ -n "${PARK_META_LOCK:-}" ]; then
    fm_lock_release "$PARK_META_LOCK" || true
  fi
  if [ -n "$PAUSE_ORDER_LOCK" ]; then fm_lock_release "$PAUSE_ORDER_LOCK" || true; fi
  # Remove the dialog file while the lock is still held: once it is released,
  # the next lifecycle command for this task writes the same path.
  if [ -n "${FM_COMPOSER_DIALOG_SINK:-}" ]; then
    rm -f "$FM_COMPOSER_DIALOG_SINK"
  fi
  if [ "$CONTROL_LOCK_HELD" = 1 ]; then
    CONTROL_LOCK_HELD=0
    fm_lock_release "$CONTROL_LOCK" || released=0
  fi
  if [ -n "$CONTROL_ARCHIVE_PROJECT_LOCK" ]; then
    fm_lock_release "$CONTROL_ARCHIVE_PROJECT_LOCK" || released=0
  fi
  if declare -F fm_lease_guard_release >/dev/null 2>&1; then
    fm_lease_guard_release || released=0
  fi
  fm_diag_flow_end "$status" 2>/dev/null || :
  # The allocator and the other task's lifecycle use the same lock order.
  # Reclaim capacity only after releasing every lock of this resume attempt.
  if [ "$status" = 75 ] && [ "$released" = 1 ] && [ -n "$CONTROL_ARCHIVE_RECLAIM" ] &&
     [ "${FM_ARCHIVE_RECLAIM_ATTEMPT:-0}" != 1 ] &&
     FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
       bash "$SCRIPT_DIR/fm-worktree-archive.sh" oldest "$CONTROL_ARCHIVE_RECLAIM" "$ID" >&2; then
    trap - EXIT
    FM_ARCHIVE_RECLAIM_ATTEMPT=1 exec bash "$SCRIPT_DIR/fm-control.sh" "${CONTROL_REQUEST[@]}"
  fi
  return "$status"
}

# --- argument parsing -------------------------------------------------------

RAW_ID=${1:-}
VERB=${2:-}
[ -n "$RAW_ID" ] && [ -n "$VERB" ] || { usage >&2; exit 2; }
shift 2

if ! fm_control_verb_allowed "$VERB"; then
  {
    echo "error: '$VERB' is not a control verb"
    echo "allowed verbs:"
    fm_control_verbs | sed 's/^/  /'
  } >&2
  exit 2
fi

NEW_HARNESS=
NEW_MODEL=
NEW_EFFORT=
HARNESS_SET=0
MODEL_SET=0
EFFORT_SET=0
NOTE=
NOTE_SET=0
PARK_WHEN_IDLE=0
RELAUNCH_IF_DEAD=0
RELAY_GENERATION=
RESUME_RECORD_FOR=
control_want_value=
for control_arg in "$@"; do
  if [ -n "$control_want_value" ]; then
    case "$control_arg" in
      --*) die "--$control_want_value requires a value" ;;
    esac
    case "$control_want_value" in
      harness) NEW_HARNESS=$control_arg; HARNESS_SET=1 ;;
      model) NEW_MODEL=$control_arg; MODEL_SET=1 ;;
      effort) NEW_EFFORT=$control_arg; EFFORT_SET=1 ;;
      record_for)
        [[ "$control_arg" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "invalid launch generation"
        RESUME_RECORD_FOR=$control_arg ;;
      relay_generation)
        [[ "$control_arg" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die 'invalid relay generation'
        RELAY_GENERATION=$control_arg ;;
      note) NOTE=$control_arg; NOTE_SET=1 ;;
      note_file)
        [ -f "$control_arg" ] || die "--note-file '$control_arg' is not a readable file"
        NOTE=$(cat "$control_arg")
        NOTE_SET=1
        ;;
    esac
    control_want_value=
    continue
  fi
  case "$control_arg" in
    --harness) control_want_value=harness ;;
    --harness=*) NEW_HARNESS=${control_arg#--harness=}; HARNESS_SET=1 ;;
    --model) control_want_value=model ;;
    --model=*) NEW_MODEL=${control_arg#--model=}; MODEL_SET=1 ;;
    --effort) control_want_value=effort ;;
    --effort=*) NEW_EFFORT=${control_arg#--effort=}; EFFORT_SET=1 ;;
    --note) control_want_value=note ;;
    --note=*) NOTE=${control_arg#--note=}; NOTE_SET=1 ;;
    --note-file) control_want_value=note_file ;;
    --when-idle) PARK_WHEN_IDLE=1 ;;
    --record-for) control_want_value=record_for ;;
    --if-dead) RELAUNCH_IF_DEAD=1 ;;
    --relay-generation) control_want_value=relay_generation ;;
    --note-file=*)
      [ -f "${control_arg#--note-file=}" ] || die "--note-file '${control_arg#--note-file=}' is not a readable file"
      NOTE=$(cat "${control_arg#--note-file=}")
      NOTE_SET=1
      ;;
    *) die "unexpected argument '$control_arg'" ;;
  esac
done
if [ -n "$control_want_value" ]; then
  [ "$control_want_value" = note_file ] && die "--note-file requires a value"
  die "--$control_want_value requires a value"
fi

if [ "$VERB" != relaunch ] && [ "$VERB" != resume ]; then
  [ "$HARNESS_SET" = 0 ] && [ "$MODEL_SET" = 0 ] && [ "$EFFORT_SET" = 0 ] && [ "$NOTE_SET" = 0 ] \
    || die "--harness, --model and --effort apply to 'relaunch' or 'resume'; --note applies to 'relaunch' only"
fi
[ "$VERB" != resume ] || [ "$NOTE_SET" = 0 ] || die "resume uses the saved progress note"
if [ -n "$RESUME_RECORD_FOR" ]; then
  [ "$VERB:$HARNESS_SET:$MODEL_SET:$EFFORT_SET" = resume:1:1:1 ] ||
    die "--record-for requires resume with a complete explicit profile"
  fm_control_harness_supported "$NEW_HARNESS" || die "unverified target harness"
  [[ "$NEW_MODEL" =~ ^[A-Za-z0-9][A-Za-z0-9_.:+/-]*$ ]] || die "invalid model name"
fi
[ "$VERB" = park ] || [ "$PARK_WHEN_IDLE" = 0 ] || die "--when-idle applies to 'park' only"
[ "$VERB" = relaunch ] || [ "$RELAUNCH_IF_DEAD" = 0 ] || die "--if-dead applies to 'relaunch' only"
if [ -n "$RELAY_GENERATION" ]; then
  [ "$VERB:$RELAUNCH_IF_DEAD:$NOTE_SET" = relaunch:0:0 ] ||
    die "--relay-generation applies to relaunch and uses its own handoff note"
fi
[ "$HARNESS_SET" = 0 ] || [ -n "$NEW_HARNESS" ] || die "--harness requires a non-empty value"
[ "$MODEL_SET" = 0 ] || [ -n "$NEW_MODEL" ] || die "--model requires a non-empty value"
[ "$EFFORT_SET" = 0 ] || [ -n "$NEW_EFFORT" ] || die "--effort requires a non-empty value"
case "$NEW_EFFORT" in
  ''|default|low|medium|high|xhigh|max|ultra) ;;
  *) die "--effort must be one of default, low, medium, high, xhigh, max, ultra" ;;
esac

# --- exact task-id resolution ----------------------------------------------

case "$RAW_ID" in
  *:*) die "'$RAW_ID' is an explicit backend endpoint; fm-control accepts an exact task id only, so a lifecycle command can never land on an endpoint this home does not own" ;;
esac
if ! fm_task_id_creation_valid "$RAW_ID"; then
  die "'$RAW_ID' is not a valid task id"
fi
ID=$RAW_ID
# shellcheck source=bin/fm-diag.sh
if . "$SCRIPT_DIR/fm-diag.sh" 2>/dev/null; then
  case "$VERB" in
    park|resume|relaunch|interrupt|exit)
      fm_diag_flow_begin "$VERB" "$ID" admission 2>/dev/null || :
      trap 'fm_diag_flow_end "$?" 2>/dev/null || :' EXIT ;;
  esac
fi
# Supervision lease guard: lifecycle control is overlap territory between the
# two Pi supervision actors; refuse while the OTHER actor holds this task's
# live lease (contract: bin/fm-lease-lib.sh; no-op in homes without leases).
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
fm_lease_guard "$ID" "lifecycle control (fm-control)"
# shellcheck source=bin/fm-autodispatch-pause-lib.sh
. "$SCRIPT_DIR/fm-autodispatch-pause-lib.sh"
case "$VERB" in
  resume|relaunch)
    if [ "$(fm_meta_get "$STATE/$ID.meta" kind)" != secondmate ]; then
      fm_general_pause_admit "$STATE" "$ID" || exit $?
    fi
    # A second resume can otherwise reserve memory, block for a minute,
    # then report that the first resume already consumed the park record.
    # A park still in progress retains its ordinary wait below.
    if [ "$VERB" = resume ] && [ -z "$RESUME_RECORD_FOR" ] &&
      [ -f "$STATE/.control-$ID.lock/pid" ] && fm_task_parking_confirmed "$STATE/$ID.parked"; then
      control_owner=''
      fm_lock_read_value control_owner "$STATE/.control-$ID.lock/pid"
      if [[ $control_owner =~ ^[1-9][0-9]*$ ]] && fm_pid_alive "$control_owner" &&
        fm_lock_birth_matches "$STATE/.control-$ID.lock" "$control_owner"; then
        fm_diag_flow_step control-lock 2>/dev/null || :
        fm_diag_flow_end 75 control-busy 2>/dev/null || :
        echo "deferred: another lifecycle action owns the parked worker $ID" >&2
        exit 75
      fi
    fi
    if [ -z "$RESUME_RECORD_FOR" ] && [ "$(fm_meta_get "$STATE/$ID.meta" kind)" != secondmate ] && [ "${FM_USAGE_PROFILE:-}" != off ]; then
      # A resume or dead-agent relaunch adds an agent session to the machine;
      # a relay or live relaunch replaces one. Both ask the resource governor
      # (bin/fm-governor.py), which defers them (75) under its usage profile.
      governor_kind=session
      [ "$VERB:$RELAUNCH_IF_DEAD" != relaunch:0 ] || governor_kind=replacement
      governor_rc=0
      governor_verdict=$(FM_CONFIG_OVERRIDE="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}" \
        python3 -B "$SCRIPT_DIR/fm-governor.py" admit "$governor_kind" --owner "$ID") || governor_rc=$?
      if [ "$governor_rc" -eq 75 ]; then
        fm_diag_resource_reason "$governor_verdict" 2>/dev/null || :
        echo "deferred: machine: ${governor_verdict#defer }; task $ID stays parked and will be retried" >&2
        exit 75
      fi
      [ "$governor_rc" -eq 0 ] || echo "fm-control: resource governor unavailable (exit $governor_rc); continuing" >&2
    fi
    ;;
esac
CONTROL_LOCK="$STATE/.control-$ID.lock"
fm_diag_flow_step control-lock 2>/dev/null || :
FM_COMPOSER_DIALOG_SINK=
trap control_cleanup EXIT
if [ "$VERB" = resume ] && [ -z "$RESUME_RECORD_FOR" ] && [ -n "$(fm_meta_get "$STATE/$ID.meta" archive_ref)" ] &&
   [ -z "$(fm_meta_get "$STATE/$ID.meta" worktree)" ]; then
  archive_project=$(fm_meta_get "$STATE/$ID.meta" project)
  archive_lock=$(fm_treehouse_project_lock_path "$archive_project") || exit 1
  if ! fm_lock_try_acquire "$archive_lock"; then
    echo "deferred: another Treehouse allocation or return is in progress for $archive_project" >&2
    exit 75
  fi
  CONTROL_ARCHIVE_PROJECT_LOCK=$archive_lock
fi
if [ "$VERB" = park ] && [ -n "${FM_GENERAL_PAUSE_EPOCH:-}" ]; then
  # The foreground order and watcher may reach the same worker together.
  fm_lock_acquire_wait_max "$CONTROL_LOCK" 280 || die "task $ID is still under lifecycle control"
elif [ "$VERB" = resume ]; then
  # A response can arrive during park's stop/close; let that action finish.
  fm_lock_acquire_wait_max "$CONTROL_LOCK" 60 \
    || die "another lifecycle action is still running for task $ID"
else
  fm_lock_try_acquire "$CONTROL_LOCK" \
    || die "another lifecycle action is already running for task $ID"
fi
CONTROL_LOCK_HELD=1
# do_exit runs in a command substitution. That subshell does not run this
# EXIT trap, so the parent has to hold the path the trap removes. Set it
# only once the lock is held: a process that loses the lock runs the same
# trap, and would remove the file the lock holder is reading.
if [ -z "$RESUME_RECORD_FOR" ]; then
  FM_COMPOSER_DIALOG_SINK=$STATE/$ID.composer-dialog
fi
META="$STATE/$ID.meta"
fm_diag_flow_step endpoint 2>/dev/null || :
if [ ! -f "$META" ]; then
  case "$RAW_ID" in
    fm-*)
      if [ -f "$STATE/${RAW_ID#fm-}.meta" ]; then
        die "'$RAW_ID' is a window label, not a task id; pass the exact task id '${RAW_ID#fm-}'"
      fi
      ;;
  esac
  die "no task '$ID' in $STATE (fm-control resolves an exact task id only)"
fi

# A remotely placed secondmate records its endpoint on ANOTHER host, so every
# postcondition this plane verifies - the agent-state classification, the busy
# verdict, the endpoint's existence - would be read here for an endpoint that
# does not live here. Endpoint validation already refuses such a record, since
# `window=remote:<id>` can never match a local backend's required shape, so
# nothing can be delivered to a wrong endpoint either way. What that refusal
# cannot say is WHY, and "malformed metadata" is the wrong thing to tell an
# operator about a correctly configured remote route. Name the placement
# instead, using the same `remote_host` signal bin/fm-send.sh routes on.
if [ -n "$(fm_meta_get "$META" remote_host)" ]; then
  die "task $ID is a remotely placed secondmate on $(fm_meta_get "$META" remote_host); its agent runs outside this home, so no lifecycle action here could verify that it interrupted, stopped, or came back. Drive its lifecycle on that host, and reconcile it through the secondmate recovery path rather than this plane"
fi

control_endpoint_scope=
[ "$VERB" != resume ] || control_endpoint_scope='parked-archive'
# A general pause must also confirm workers whose copy was returned to the
# pool. Validate the parked identity only. WT below stays empty so no test
# or process can be cancelled by the path of a subsequent occupant.
if [ "$VERB" = park ] && [ -n "${FM_GENERAL_PAUSE_EPOCH:-}" ] &&
  [ -f "$STATE/.pause-general" ] && fm_general_pause_applies "$STATE" "$ID"; then
  control_endpoint_scope='parked-archive'
fi
fm_backend_validate_task_endpoint "$META" "$ID" "$control_endpoint_scope" || exit 1
BACKEND=$FM_BACKEND_VALIDATED_BACKEND
T=$FM_BACKEND_VALIDATED_TARGET
LABEL="fm-$ID"
RECORDED_HARNESS=$(fm_meta_get "$META" harness)
KIND=$(fm_meta_get "$META" kind)
WT=$(fm_meta_get "$META" worktree)
[ -n "$KIND" ] || KIND=ship
# OpenCode's composer exit key changed between its 1.x and 2.x lines; the major
# spawn detected is recorded here so the exit command below matches the running
# agent. Absent (a legacy record or a non-opencode task) it stays empty.

HARNESS=$(fm_control_harness_family "$RECORDED_HARNESS") \
  || die "task $ID records harness '${RECORDED_HARNESS:-none}', which has no verified control mechanics; fm-control refuses to guess an interrupt key or exit command"
fm_control_harness_supported "$HARNESS" \
  || die "task $ID records harness '${RECORDED_HARNESS:-none}', which has no verified control mechanics; fm-control refuses to guess an interrupt key or exit command"

if [ -n "$RESUME_RECORD_FOR" ]; then
  case "$KIND" in ship|scout|host) ;; *) die "cannot select a worker profile for $KIND" ;; esac
  generation=$(fm_backend_meta_exact_value "$META" spawn_gen) || die "no unique launch generation for $ID"
  [ "$generation" = "$RESUME_RECORD_FOR" ] || die "the launch of $ID changed before profile selection"
  choice="$STATE/$ID.next-resume"
  [ ! -L "$choice" ] && [ ! -d "$choice" ] || die "invalid resume record for $ID"
  staged=$(mktemp "$choice.XXXXXX") || exit 1
  if ! printf '%s\t%s\t%s\t%s\n' "$generation" "$NEW_HARNESS" "$NEW_MODEL" "$NEW_EFFORT" > "$staged" ||
    ! mv -f "$staged" "$choice"; then
    rm -f -- "$staged"
    die "could not record the resume choice for $ID"
  fi
  printf 'recorded next resume for %s launch %s\n' "$ID" "$generation"
  exit 0
fi

fm_backend_validate "$BACKEND" || exit 1

# --- shared helpers ---------------------------------------------------------

agent_state() {
  fm_backend_agent_state "$BACKEND" "$T"
}

busy_verdict() {
  fm_busy_classify_meta "$META" "$ID" "$STATE"
}

# Charge the whole polling round, including terminal reads, to a monotonic
# deadline. Finish an in-flight observation so a slow read can still prove
# the transition. Python provides fractional seconds on stock macOS Bash.
wait_deadline() {  # <timeout>
  python3 -c 'import sys, time; print(time.monotonic() + float(sys.argv[1]))' "$1"
}

wait_poll() {  # <deadline> [maximum poll interval]
  python3 - "$1" "$POLL" "${2:-$POLL}" <<'PY'
import sys
import time

deadline, poll, maximum = map(float, sys.argv[1:])
remaining = deadline - time.monotonic()
if remaining <= 0:
    sys.exit(1)
time.sleep(min(poll, maximum, remaining))
PY
}

# Read the viewport with the same dialog classifier as the submit guard,
# without a full composer/identity probe on every stop observation.
read_exit_dialog() {
  local screen
  fm_backend_source "$BACKEND" || return 1
  screen=$(fm_backend_visible_capture "$BACKEND" "$T" "$LABEL" 2>/dev/null) || return 1
  fm_composer_blocking_dialog "$screen"
}

# Print the last state and return 124 when the wait expires. In Claude's
# post-submit wait, read the dialog first so an alive check follows that
# snapshot before any key is sent to it.
wait_agent_state() {  # <timeout> <wanted> [exit harness]
  local deadline state dialog watching=${3:-}
  deadline=$(wait_deadline "$1") || die "could not start the agent-state wait"
  while :; do
    dialog=
    if [ "$watching" = claude ]; then dialog=$(read_exit_dialog) || dialog=; fi
    state=$(agent_state)
    if [ "$state" = "$2" ]; then
      printf '%s' "$state"
      return 0
    fi
    if [ "$state" = alive ] && [ -n "$dialog" ]; then answer_blocking_prompt "$dialog"; fi
    wait_poll "$deadline" || break
  done
  printf '%s' "$state"
  return 124
}

require_state_verified_backend() {  # <verb>
  fm_control_backend_state_verified "$BACKEND" && return 0
  die "task $ID runs on the $BACKEND backend, which has no recovery-grade agent-state classifier, so '$1' cannot prove the agent actually stopped; refusing rather than reporting an unproven transition as done"
}

# refuse_blocking_prompt: the screen is a dialog a confirming Enter would
# answer. Name it and stop. Do not type Escape or an option: both dismiss
# or choose.
refuse_blocking_prompt() {  # <dialog-name>
  die "task $ID is blocked on a prompt: $1. Refusing to type Enter into it."
}

# answer_blocking_prompt: the Claude exit picker means native background work
# is still running. Its selected row stops that work, and this verb reclaims
# the remaining processes afterward, so neither Enter nor an option is safe.
# Its own Esc cancels and keeps the agent and the tasks: send that, prove the
# picker closed, and exit 75 so a caller retries after the work finishes.
# Every other recognised dialog is refused untouched.
answer_blocking_prompt() {  # <dialog-name>
  local deadline dialog
  [ "$1" = 'Claude background-task exit picker' ] || refuse_blocking_prompt "$1"
  fm_backend_send_key "$BACKEND" "$T" Escape "$LABEL" \
    || die "task $ID shows the $1 and the cancel key could not be sent"
  deadline=$(wait_deadline "$SETTLE_WAIT") || die "could not start the picker dismissal wait"
  while :; do
    dialog=$(read_exit_dialog) || dialog=
    [ "$dialog" = "$1" ] || break
    wait_poll "$deadline" \
      || die "task $ID is blocked on a prompt: $1, which stayed open after its cancel key"
  done
  [ "$(agent_state)" = alive ] || die "task $ID's agent is no longer alive after cancelling the $1"
  echo "error: exit-deferred $ID: background work is still running; the exit was cancelled and the agent and its tasks keep running. Retry after that work finishes" >&2
  exit 75
}

# Return the live composer after leaving Claude's task viewer. The details
# close with Escape. If focus remains on the task chip, Up returns it to
# the composer.
# The exit picker continues to defer while background work is running.
exit_composer_state() {
  local composer dialog previous='' key deadline
  deadline=$(wait_deadline "$SETTLE_WAIT") || die "could not start the composer wait"
  while :; do
    : > "$FM_COMPOSER_DIALOG_SINK" || die "task $ID's dialog check could not be recorded"
    composer=$(fm_backend_composer_state "$BACKEND" "$T" "$LABEL" 2>/dev/null) || composer=unknown
    dialog=$(cat "$FM_COMPOSER_DIALOG_SINK") || die "task $ID's dialog check could not be read"
    if [ -z "$dialog" ]; then
      printf '%s' "$composer"
      return 0
    fi
    case "$HARNESS:$dialog" in
      'claude:Claude background-task details') key=Escape ;;
      'claude:Claude background-task focus') key=Up ;;
      *) answer_blocking_prompt "$dialog" ;;
    esac
    if [ "$dialog" != "$previous" ]; then
      fm_backend_send_key "$BACKEND" "$T" "$key" "$LABEL" ||
        die "task $ID shows the $dialog and its navigation key could not be sent"
      previous=$dialog
    fi
    wait_poll "$deadline" ||
      die "task $ID is blocked on a prompt: $dialog, which stayed open after its navigation key"
  done
}

# rendered_matches <ere>: whether any row of the visible viewport matches.
# An unreadable viewport is a no, so every caller treats it as missing proof.
rendered_matches() {  # <ere>
  local screen
  screen=$(fm_backend_visible_capture "$BACKEND" "$T" "$LABEL" 2>/dev/null) || return 1
  printf '%s\n' "$screen" | grep -Eq -- "$1"
}

# wait_rendered <ere> <timeout>: poll the viewport until a row matches.
wait_rendered() {  # <ere> <timeout>
  local deadline
  deadline=$(wait_deadline "$2") || die "could not start the viewport wait"
  while :; do
    rendered_matches "$1" && return 0
    wait_poll "$deadline" 0.1 || return 1
  done
}

# dismiss_interrupt_hazard <key> <ere>: after the presses, close a surface a
# mistimed press opened (an interrupt hazard) with one more key, before
# anything else can be typed into it. Sets INTERRUPT_HAZARD.
dismiss_interrupt_hazard() {  # <key> <ere>
  local key=$1 hazard=$2 gap
  gap=$(fm_control_interrupt_press_gap "$HARNESS")
  sleep "$gap"
  rendered_matches "$hazard" || return 0
  fm_backend_send_key "$BACKEND" "$T" "$key" "$LABEL" \
    || die "task $ID shows the $HARNESS revert picker after its interrupt, and the $key that closes it was not delivered; nothing else was typed. Close it with $key, never Enter, before any other action"
  sleep "$gap"
  ! rendered_matches "$hazard" \
    || die "task $ID still shows the $HARNESS revert picker after one $key; nothing else was typed. Close it with $key, never Enter, before any other action"
  INTERRUPT_HAZARD=dismissed
}

# send_interrupt_keys: deliver the harness's interrupt key the verified number
# of times, then the composer-clear key when the adapter needs one. Refuses
# before sending anything when the backend cannot deliver either key, because
# an interrupt that cancels the turn but leaves the restored prompt in the
# composer would make the next submitted line concatenate onto it. An adapter
# with an arm signal (fm_control_interrupt_arm_signal) gets each later press
# only after the viewport proves the first one armed a running turn, and never
# sooner than its press gap; without that proof INTERRUPT_ARMED=no and no
# further press is sent. Its hazard surface is then closed before returning.
send_interrupt_keys() {
  local key repeat clear arm hazard gap i=0
  key=$(fm_control_interrupt_key "$HARNESS")
  repeat=$(fm_control_interrupt_repeat "$HARNESS")
  clear=$(fm_control_interrupt_clear_key "$HARNESS")
  arm=$(fm_control_interrupt_arm_signal "$HARNESS")
  hazard=$(fm_control_interrupt_hazard_signal "$HARNESS")
  gap=$(fm_control_interrupt_press_gap "$HARNESS")
  fm_control_backend_supports_key "$BACKEND" "$key" \
    || die "harness $HARNESS interrupts with $key, which the $BACKEND backend cannot deliver; refusing to send a different key"
  [ -z "$clear" ] || fm_control_backend_supports_key "$BACKEND" "$clear" \
    || die "harness $HARNESS needs $clear to clear its composer after an interrupt, which the $BACKEND backend cannot deliver; refusing to leave the cancelled prompt where the next submitted line would concatenate onto it"
  [ -z "$arm$hazard" ] || fm_backend_visible_capture_supported "$BACKEND" \
    || die "harness $HARNESS must see its screen between interrupt presses, because a repeated $key on an idle agent opens its revert picker, and the $BACKEND backend has no verified viewport read; refusing to press blind"
  INTERRUPT_ARMED=yes
  INTERRUPT_HAZARD=none
  while [ "$i" -lt "$repeat" ]; do
    fm_backend_send_key "$BACKEND" "$T" "$key" "$LABEL" \
      || die "interrupt key $key was not delivered to task $ID on $BACKEND"
    i=$((i + 1))
    [ "$i" -lt "$repeat" ] || break
    sleep "$gap"
    if [ -n "$arm" ] && ! wait_rendered "$arm" "$ARM_WAIT"; then
      INTERRUPT_ARMED=no
      break
    fi
  done
  [ -z "$hazard" ] || dismiss_interrupt_hazard "$key" "$hazard"
  [ -z "$clear" ] || fm_backend_send_key "$BACKEND" "$T" "$clear" "$LABEL" \
    || die "interrupt key $key reached task $ID, but $clear did not, so its composer still holds the cancelled prompt; clear it before the next lifecycle action"
}

# deliver_interrupt: deliver and observe the strongest adapter-owned
# cancellation claim available after delivery. `not-running` means an armed
# adapter's first press rendered no running turn, so nothing was cancelled; a
# dismissed revert picker is reported beside the claim.
deliver_interrupt() {
  local cancel
  send_interrupt_keys
  if [ "$INTERRUPT_ARMED" = no ]; then
    cancel=not-running
  else
    cancel=unconfirmed
  fi
  [ "$INTERRUPT_HAZARD" = none ] || cancel="$cancel revert-picker=$INTERRUPT_HAZARD"
  printf '%s' "$cancel"
}

verify_interrupt_running() {
  local proof after
  fm_backend_target_exists "$BACKEND" "$T" "$LABEL" \
    || die "task $ID's endpoint disappeared while interrupting it; no further control action is safe"
  proof=endpoint
  if fm_control_backend_state_verified "$BACKEND"; then
    # An interrupt cancels a turn; it must never have stopped the agent. This
    # is the postcondition that separates a landed interrupt from an accident.
    after=$(agent_state)
    [ "$after" = alive ] \
      || die "task $ID's agent is '$after' after its interrupt key; an interrupt must leave the agent running"
    proof=agent-alive
  fi
  printf '%s' "$proof"
}

do_interrupt() {
  local proof cancel
  cancel=$(deliver_interrupt) || return $?
  proof=$(verify_interrupt_running) || return $?
  printf '%s cancel=%s' "$proof" "$cancel"
}

# Drop busy_gen from the task record when it still names <gen>.
# fm-busy-event.sh owns the sidecar and the record; fm_backlog_atomic_transition
# publish owns the task record. Clearing the line inside the busy writer would
# take the task-record lock that teardown and spawn already hold; the busy
# writer is their child process, so it would wait on a live holder that is
# itself waiting on the child, and neither would ever proceed.
clear_retired_meta_busy_gen() {  # <gen>
  local gen=$1 meta="$STATE/$ID.meta" lock tmp current line
  [ -n "$gen" ] || return 0
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 0
  if ! declare -F fm_backlog_atomic_transition >/dev/null 2>&1; then
    # shellcheck source=bin/fm-tasks-axi-lib.sh
    . "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
    # shellcheck source=bin/fm-backlog-transition-lib.sh
    . "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
  fi
  lock=$(fm_meta_lock_path "$meta") || return 1
  fm_lock_acquire_wait "$lock"
  current=$(fm_meta_get "$meta" busy_gen)
  if [ "$current" != "$gen" ]; then
    fm_lock_release "$lock"
    return 0
  fi
  tmp=$(mktemp "$STATE/.$ID.meta.retire.XXXXXX") || {
    fm_lock_release "$lock"
    return 1
  }
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      busy_gen=*) ;;
      *)
        printf '%s\n' "$line" >> "$tmp" || {
          rm -f "$tmp"
          fm_lock_release "$lock"
          return 1
        }
        ;;
    esac
  done < "$meta" || {
    rm -f "$tmp"
    fm_lock_release "$lock"
    return 1
  }
  if ! fm_backlog_atomic_transition publish "$tmp" "$meta" "task record" "$STATE"; then
    rm -f "$tmp"
    fm_lock_release "$lock"
    return 1
  fi
  fm_lock_release "$lock"
}

retire_busy_incarnation() {
  local gen=
  if [ -f "$STATE/$ID.busy-gen" ]; then
    gen=$(fm_busy_current_gen "$STATE" "$ID" 2>/dev/null || true)
    if [ -n "$gen" ] \
      && "$SCRIPT_DIR/fm-busy-event.sh" retire "$STATE" "$ID" --gen "$gen" >/dev/null 2>&1; then
      rm -f -- "$STATE/$ID.$gen.claude-context.json"
      clear_retired_meta_busy_gen "$gen" || true
    fi
  fi
}

# do_exit: stop the running agent, preserving endpoint and worktree. Prints
# `already-stopped`, `endpoint-gone`, or `stopped`.
do_exit_agent() {
  local state cmd hazard verdict composer_state cancel absence interrupt_result=not-needed dialog activity failure usage_gen
  require_state_verified_backend exit
  state=$(agent_state)
  case "$state" in
    dead)
      printf 'already-stopped'
      return 0
      ;;
    alive) ;;
    *)
      fm_control_absence_recheck_applies "$BACKEND" "$state" \
        || die "task $ID's endpoint reads '$state' rather than a positively classified state; refusing to send a lifecycle command into an unattributed endpoint"
      # `missing` on its own is not a finding about the endpoint: it conflates
      # "destroyed" with "unreachable from this seat". Route it through the
      # control plane's one absence proof - the same one the relaunch gate uses
      # - and report what that proof actually established, never more.
      absence=$(fm_control_endpoint_absence_verdict "$BACKEND" "$T" "$META")
      case "${absence%%$'\t'*}" in
        gone)
          # Proven gone, so the agent that lived in it went with it: exit's
          # postcondition already holds and there is nothing to send. Its own
          # outcome rather than `already-stopped`, because the endpoint this
          # verb normally preserves did not survive. The worktree and every
          # uncommitted change are untouched, and `relaunch` re-creates the
          # endpoint from here.
          printf 'endpoint-gone'
          return 0
          ;;
        dead)
          # The endpoint was only unreachable and is there after all, holding
          # no agent - a herdr pane whose session server was merely stopped is
          # the common case. Nothing is gone, so this is the ordinary
          # already-stopped outcome.
          printf 'already-stopped'
          return 0
          ;;
        alive)
          # The agent came back with its endpoint. Fall through to the ordinary
          # alive path: interrupt if busy, then the harness's exit command.
          ;;
        *)
          die "task $ID's endpoint $T reads '$state', but ${absence#*$'\t'}; exit will not claim an agent stopped at an address it cannot trust, nor send lifecycle input to one"
          ;;
      esac
      ;;
  esac
  # An automatic recovery may have observed a dead endpoint just before this
  # check. Never turn that stale observation into an exit of a live agent.
  [ "$RELAUNCH_IF_DEAD" != 1 ] || die "task $ID is no longer confirmed dead"
  if [ -n "$RELAUNCH_PRESENTATION_LOCK" ] && [ -z "$RELAUNCH_HERDR_ROUTE" ]; then
    die "task $ID became live without a verified Herdr relaunch route"
  fi
  # Sample while the task-owned server exists, before the final activity
  # and composer checks so the optional read cannot age their verdicts.
  if [ "$HARNESS" = codex ] && [ "$KIND" != secondmate ] &&
     usage_gen=$(fm_busy_current_gen "$STATE" "$ID") &&
     [ -f "$STATE/$ID.codex-owner.$usage_gen.json" ]; then
    _fm_wake_require_timeout && fm_run_timed 2 python3 "$SCRIPT_DIR/fm-codex-activity.py" \
      closing-usage "$STATE" "$ID" >/dev/null 2>&1 || true
  fi
  # An ordinary explicit exit may interrupt. Automatic retirement must
  # instead yield if a new turn started after its earlier idle observation.
  if [ -n "${park_failure:-}" ]; then
    if ! failure=$(fm_busy_turn_failure "$META" "$ID" "$STATE") ||
      [ "${failure%%$'\t'*}" != "$park_failure" ]; then
      printf 'deferred: worker %s failure changed before exit\n' "$ID" >&2
      return 75
    fi
    activity='failed codex-turn'
  else
    activity=$(busy_verdict)
  fi
  if [[ "$activity" != idle* ]] && [ -z "${park_failure:-}" ]; then
    if [ "$PARK_WHEN_IDLE" = 1 ] ||
       { [ -n "$RELAY_GENERATION" ] &&
         { [ "${FM_BACKLOG_WORK_BUSY_WAITED:-0}" = 1 ] ||
           [ -f "$DATA/$ID/relay-deferred-$RELAY_GENERATION" ]; }; }; then
      printf 'deferred: worker %s activity changed before automatic exit (%s)\n' "$ID" "$activity" >&2
      return 75
    fi
  fi
  case "$activity" in
    busy*)
      cancel=$(deliver_interrupt) || return $?
      state=$(agent_state)
      case "$state" in
        dead)
          retire_busy_incarnation
          printf 'stopped'
          return 0
          ;;
        alive) interrupt_result="delivered verified=agent-alive cancel=$cancel" ;;
        missing) die "task $ID's recorded endpoint disappeared after interrupt delivery, so exit cannot prove whether the agent stopped" ;;
        *) die "task $ID's endpoint reads '$state' after interrupt delivery rather than a positively classified state; exit cannot prove whether the agent stopped" ;;
      esac
      ;;
  esac
  cmd=$(fm_control_exit_command "$HARNESS")
  hazard=$(fm_control_interrupt_hazard_signal "$HARNESS")
  if [ -n "$hazard" ] && rendered_matches "$hazard"; then
    die "task $ID shows the $HARNESS revert picker, where typed text becomes a search and Enter reverts file changes; refusing to type the $cmd exit command. Close it with $(fm_control_interrupt_key "$HARNESS"), never Enter, then retry '$VERB'"
  fi
  composer_state=$(exit_composer_state) || return $?
  case "$composer_state" in
    empty) ;;
    pending)
      die "task $ID's composer visibly holds pending text; refusing to type the $cmd exit command because it would concatenate onto that text. Clear or submit the pending text, then retry '$VERB'"
      ;;
    *)
      die "task $ID's composer state is '$composer_state', not proven empty; refusing to type the $cmd exit command because it could concatenate onto existing text. Clear the composer, then retry '$VERB'"
      ;;
  esac
  # The submit verdict is NOT the postcondition here: a successful exit command
  # destroys the composer the verdict is read from, so a post-exit read can
  # legitimately report anything. Only a hard transport failure aborts; the
  # authoritative proof is the agent-state wait below. The retried Enter still
  # matters, because a slash command opens a completion popup on some TUIs that
  # swallows the first Enter. OpenCode 2 exits from an empty composer on a
  # single Ctrl-C (verified on 2.0.11, 2.0.21, and 2.0.22); typing /exit also
  # exits but opens a completion popup, so the raw key plane avoids that popup
  # interacting with the typed submit verification. A Ctrl-C over leftover
  # composer text only clears it, so Ctrl-U clears the composer first and one
  # more Ctrl-C follows if the agent is still alive.
  case "$cmd" in
    C-c)
      fm_backend_send_key "$BACKEND" "$T" C-u "$LABEL" \
        || die "the exit key could not be sent to task $ID on $BACKEND"
      fm_backend_send_key "$BACKEND" "$T" C-c "$LABEL" \
        || die "the exit key could not be sent to task $ID on $BACKEND"
      if ! wait_agent_state "$SETTLE_WAIT" dead >/dev/null; then
        fm_backend_send_key "$BACKEND" "$T" C-c "$LABEL" \
          || die "the exit key could not be sent to task $ID on $BACKEND"
      fi
      ;;
    *)
      verdict=$(FM_SEND_REQUIRE_EMPTY=1 fm_backend_send_text_submit "$BACKEND" "$T" "$cmd" "$EXIT_RETRIES" "$POLL" 1.2 "$LABEL") \
        || verdict=send-failed
      # The submitting Enter can open the picker. The agent is still alive, and
      # another Enter would confirm the selected row. A dead agent may leave the
      # same text behind; that is not a prompt still waiting.
      if [ -s "${FM_COMPOSER_DIALOG_SINK:-}" ]; then
        dialog=$(cat "$FM_COMPOSER_DIALOG_SINK")
        if [ "$(agent_state)" != dead ]; then
          answer_blocking_prompt "$dialog"
        fi
      fi
      [ "$verdict" != send-failed ] \
        || die "the exit command could not be sent to task $ID on $BACKEND"
      ;;
  esac
  state=$(wait_agent_state "$EXIT_WAIT" dead "$HARNESS") || {
    failure=$?
    [ "$failure" = 124 ] || return "$failure"
    if [ "$HARNESS" != claude ] && dialog=$(read_exit_dialog); then
      answer_blocking_prompt "$dialog"
    fi
    die "exit-delivered $ID interrupt=$interrupt_result exit-command=delivered agent-state=$state exit=unconfirmed; the agent did not stop within ${EXIT_WAIT}s"
  }
  # The incarnation is over: retire its busy wiring so no stale record or
  # orphaned generation survives the agent that produced it.
  retire_busy_incarnation
  printf 'stopped'
}

# report_agent_screen: print the endpoint's last visible rows to stderr. An
# agent that does not stop is usually held by something only its screen shows
# (an update notice, a trust dialog, any prompt no adapter knows), so every
# failed stop carries it instead of leaving the caller to read the pane.
report_agent_screen() {
  local screen
  screen=$(fm_backend_visible_capture "$BACKEND" "$T" "$LABEL" 2>/dev/null) || {
    echo "task $ID's screen could not be read" >&2
    return 0
  }
  echo "task $ID's screen (last visible rows):" >&2
  printf '%s\n' "$screen" | awk 'NF' | tail -n 8 | sed 's/^/  | /' >&2
}

# Every successful exit path, including an already absent agent, reclaims its
# worker incarnation before relaunch can publish a replacement.
do_exit() {
  local result status
  result=$(do_exit_agent) || {
    status=$?
    [ "$status" -eq 75 ] || report_agent_screen
    return "$status"
  }
  python3 "$SCRIPT_DIR/fm-worker-processes.py" cleanup-meta "$META" "$@" >&2 || return $?
  printf '%s' "$result"
}

# --- transactional relaunch -------------------------------------------------
#
# The transaction's durable record is state/<id>.control-relaunch, with the
# prior metadata and brief preserved beside it. Every failure path runs through
# relaunch_rollback (an EXIT trap, so a refusal raised deep inside a shared
# helper is covered too) and leaves either the pre-relaunch durable record or a
# concrete, named partial state - never a task whose record claims an agent
# that is not running.

JOURNAL="$STATE/$ID.control-relaunch"
META_PRIOR="$JOURNAL.meta-prior"
NOTE_FILE="$JOURNAL.note"
RELAUNCH_META_PUBLISHED=0
RELAUNCH_AGENT_CONFIRMED=0
RELAUNCH_TX=
RECOVERED_RELAY_GEN=
RELAUNCH_BRIEF=
PRIOR_HARNESS=$HARNESS
PRIOR_RECORDED_HARNESS=$RECORDED_HARNESS
CONFIG_HARNESS=
CONFIG_MODEL=
CONFIG_EFFORT=
PRIOR_MODEL=
PRIOR_EFFORT=
TARGET_HARNESS=$HARNESS
TARGET_MODEL=
TARGET_EFFORT=

journal_write() {  # <phase> [extra-line]...
  local phase=$1
  shift
  if {
    echo "v1"
    echo "task=$ID"
    echo "phase=$phase"
    echo "ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "backend=$BACKEND"
    echo "endpoint=$T"
    echo "worktree=$WT"
    echo "kind=$KIND"
    echo "from_harness=$PRIOR_RECORDED_HARNESS"
    echo "from_model=$PRIOR_MODEL"
    echo "from_effort=$PRIOR_EFFORT"
    echo "to_harness=$TARGET_HARNESS"
    echo "to_model=$TARGET_MODEL"
    echo "to_effort=$TARGET_EFFORT"
    # Keep the source generation and transaction across every journal rewrite.
    # A relay recovering after publication must distinguish a manual relaunch.
    if [ -n "$RELAY_GENERATION" ] || [ "$phase" = failed:launching ]; then
      echo "relay_generation=${RELAY_GENERATION:-$RECOVERED_RELAY_GEN}"
    fi
    [ -z "$RELAUNCH_TX" ] || echo "relaunch_tx=$RELAUNCH_TX"
    local line
    for line in "$@"; do
      echo "$line"
    done
  } > "$JOURNAL.tmp" && mv -f "$JOURNAL.tmp" "$JOURNAL"; then
    RELAUNCH_PHASE=$phase
    return 0
  fi
  return 1
}

relaunch_rollback() {
  local state stop_status=${1:-1} saved_note=note=none
  [ "$RELAUNCH_ACTIVE" = 1 ] || return 0
  [ "$RELAUNCH_PHASE" != complete ] || return 0
  RELAUNCH_ACTIVE=0
  case "$RELAUNCH_PHASE" in
    checkpoint|noted)
      # The source instructions are never changed by the note.
      journal_write "failed:$RELAUNCH_PHASE" "rollback=instructions-restored" || true
      echo "error: relaunch of $ID was refused before its agent was touched; nothing changed" >&2
      ;;
    stopping)
      state=$(agent_state 2>/dev/null || printf unknown)
      case "$state" in
        alive)
          if [ "$stop_status" -eq 75 ]; then
            journal_write deferred:stopping "rollback=instructions-restored-agent-alive" || true
          else
            journal_write "failed:$RELAUNCH_PHASE" "rollback=instructions-restored-agent-alive" || true
            echo "error: relaunch of $ID failed while stopping the old agent, which is still running; its original instructions were restored" >&2
          fi
          ;;
        dead)
          journal_write "failed:$RELAUNCH_PHASE" "rollback=prior-record-kept-agent-dead" || true
          echo "error: $ID's agent stopped but relaunch did not reach replacement launch; no agent is running, and its work plus progress note are preserved at $WT" >&2
          ;;
        *)
          # The source instructions remain byte-identical even if the old
          # agent was not proven stopped.
          journal_write "failed:$RELAUNCH_PHASE" "rollback=instructions-restored-agent-state-$state" || true
          echo "error: relaunch of $ID failed while stopping the old agent and its state is '$state', so it was not proven stopped; its original instructions were restored and the durable record was retained for recovery" >&2
          ;;
      esac
      ;;
    exited|launching)
      if [ "$RELAUNCH_AGENT_CONFIRMED" = 1 ]; then
        journal_write "failed:$RELAUNCH_PHASE" "rollback=none-new-agent-confirmed" || true
        echo "error: $ID's replacement is running on $TARGET_HARNESS, but transaction completion could not be persisted; its published record was retained for reconciliation" >&2
      elif [ "$RELAUNCH_META_PUBLISHED" = 1 ] \
         || { [ -n "$RELAUNCH_TX" ] \
              && [ "$(fm_meta_get "$META" control_relaunch_tx)" = "$RELAUNCH_TX" ]; }; then
        # The launch owner published the new incarnation's record. Leaving it
        # in place is the honest state: the task is now recorded on the new
        # harness with no agent confirmed, which is exactly what recovery
        # reconciles. Rewriting it back to the old harness would be a second,
        # worse inaccuracy.
        journal_write "failed:$RELAUNCH_PHASE" "rollback=none-new-record-kept" || true
        echo "error: $ID was relaunched on $TARGET_HARNESS but no running agent could be confirmed; its work is preserved at $WT" >&2
      else
        [ -z "$NOTE" ] || saved_note="note_file=$NOTE_FILE"
        journal_write "failed:$RELAUNCH_PHASE" ${CHECKPOINT_LINES[@]+"${CHECKPOINT_LINES[@]}"} \
          "rollback=prior-record-kept" "$saved_note" \
          "recovery=verify the recorded endpoint and restore placement before retrying the saved handoff" || true
        echo "error: $ID's agent was stopped but the replacement did not launch; no agent is running, and its work plus the recorded progress note are preserved at $WT" >&2
      fi
      ;;
  esac
  return 0
}

resolve_relaunch_profile() {
  PRIOR_HARNESS=$HARNESS
  PRIOR_RECORDED_HARNESS=$RECORDED_HARNESS
  PRIOR_MODEL=$(fm_meta_get "$META" model)
  PRIOR_EFFORT=$(fm_meta_get "$META" effort)
  [ -n "$PRIOR_MODEL" ] || PRIOR_MODEL=default
  [ -n "$PRIOR_EFFORT" ] || PRIOR_EFFORT=default
  if [ "$HARNESS_SET" = 0 ] \
     && [ "$PRIOR_RECORDED_HARNESS" != "$PRIOR_HARNESS" ]; then
    die "task $ID records harness '$PRIOR_RECORDED_HARNESS', whose original launch command cannot be reconstructed from its recorded basename; relaunching without --harness would substitute the canonical adapter '$PRIOR_HARNESS' for the command actually running. Pass an explicit --harness to choose the replacement runtime deliberately"
  fi
  CONFIG_HARNESS=
  CONFIG_MODEL=
  CONFIG_EFFORT=
  if [ "$KIND" = secondmate ] && [ "$HARNESS_SET" = 0 ]; then
    # A secondmate's harness, model, and effort are a durable configured pin
    # that every respawn re-resolves (the secondmate-provisioning contract), so
    # a relaunch with no explicit harness picks up a newly configured one
    # instead of freezing whatever this incarnation happens to run. The mate id
    # is passed so a per-mate override line is honored here too; a crewmate or
    # scout deliberately does NOT resolve config here: their harness comes
    # from firstmate's own dispatch-profile judgment at intake, and silently
    # re-resolving it would bypass that consultation.
    if ! CONFIG_HARNESS=$("$SCRIPT_DIR/fm-harness.sh" secondmate "$ID"); then
      die "the configured secondmate runtime pin for $ID cannot be read; fix config/secondmate-harness rather than relaunching onto an unresolved runtime"
    fi
    if ! CONFIG_MODEL=$("$SCRIPT_DIR/fm-harness.sh" secondmate-model "$ID"); then
      die "the configured secondmate model pin for $ID cannot be read; fix config/secondmate-harness rather than relaunching onto an unresolved model"
    fi
    if ! CONFIG_EFFORT=$("$SCRIPT_DIR/fm-harness.sh" secondmate-effort "$ID"); then
      die "the configured secondmate effort pin for $ID cannot be read; fix config/secondmate-harness rather than relaunching onto an unresolved effort"
    fi
    case "$CONFIG_EFFORT" in
      ''|low|medium|high|xhigh|max|ultra) ;;
      *)
        echo "warning: config/secondmate-harness effort token '$CONFIG_EFFORT' is not one of low, medium, high, xhigh, max, ultra; ignoring" >&2
        CONFIG_EFFORT=
        ;;
    esac
  fi
  if [ "$HARNESS_SET" = 1 ]; then
    fm_control_harness_supported "$NEW_HARNESS" \
      || die "'$NEW_HARNESS' is not a verified harness; fm-control refuses to relaunch onto an adapter with no verified control or launch mechanics"
    TARGET_HARNESS=$NEW_HARNESS
  elif [ "$HARNESS_SET" = 0 ] && [ -n "$CONFIG_HARNESS" ]; then
    fm_control_harness_supported "$CONFIG_HARNESS" \
      || die "the configured secondmate harness '$CONFIG_HARNESS' is not verified; fm-control refuses to relaunch onto an adapter with no verified control or launch mechanics"
    TARGET_HARNESS=$CONFIG_HARNESS
  else
    TARGET_HARNESS=$PRIOR_HARNESS
  fi
  # The launch owner refuses an adapter that cannot run this task's kind, but it
  # is only reached after the old agent has been stopped. Asking the same
  # capability table here keeps that refusal on the pre-stop side of the
  # transaction, where nothing has changed yet.
  fm_control_harness_supports_kind "$TARGET_HARNESS" "$KIND" \
    || die "'$TARGET_HARNESS' is not verified to run a $KIND task, so relaunching $ID onto it would stop the running agent for a launch that must be refused; choose an adapter verified for this kind"
  # A model or effort chosen for the previous harness does not transfer to a
  # different one, so an explicit harness change resets both axes unless the
  # caller names them too.
  if [ "$MODEL_SET" = 1 ]; then
    TARGET_MODEL=$NEW_MODEL
  elif [ "$HARNESS_SET" = 0 ] && [ -n "$CONFIG_HARNESS" ]; then
    TARGET_MODEL=${CONFIG_MODEL:-default}
  elif [ "$TARGET_HARNESS" = "$PRIOR_HARNESS" ]; then
    TARGET_MODEL=$PRIOR_MODEL
  else
    TARGET_MODEL=default
  fi
  if [ "$EFFORT_SET" = 1 ]; then
    TARGET_EFFORT=$NEW_EFFORT
  elif [ "$HARNESS_SET" = 0 ] && [ -n "$CONFIG_HARNESS" ]; then
    TARGET_EFFORT=${CONFIG_EFFORT:-default}
  elif [ "$TARGET_HARNESS" = "$PRIOR_HARNESS" ]; then
    TARGET_EFFORT=$PRIOR_EFFORT
  else
    TARGET_EFFORT=default
  fi
  if [ "$TARGET_EFFORT" = ultra ]; then
    "$SCRIPT_DIR/fm-harness.sh" validate-native-effort "$TARGET_HARNESS" "$TARGET_MODEL" "$TARGET_EFFORT" || return 1
  fi
  # The launch owner applies this home's worker account pin too, but only after
  # the old agent has been stopped, so a pin that no longer resolves or is
  # signed out must refuse here, while nothing has changed yet.
  local account_model=$TARGET_MODEL account_mate=
  [ "$account_model" != default ] || account_model=
  [ "$KIND" != secondmate ] || account_mate=$ID
  fm_worker_account_select "$TARGET_HARNESS" "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}" \
    "$account_model" "$TARGET_HARNESS" "" "$account_mate" >/dev/null || return 1
  # Likewise config/crew-exclude-tools: a malformed file, or a replacement
  # runtime that cannot hide the listed tools, refuses here, before the old
  # agent stops. Secondmate agents are not covered.
  if [ "$KIND" != secondmate ]; then
    fm_exclude_tools_check "$TARGET_HARNESS" 0 "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}" >/dev/null || return 1
  fi
}

# safe_checkpoint: prove, before anything is stopped, that the work a relaunch
# must preserve is actually there and recoverable afterwards. Fills
# CHECKPOINT_LINES with the journal lines describing what it proved, and
# refuses outright when any of it cannot be established.
CHECKPOINT_LINES=()
safe_checkpoint() {
  local wt_real wt_top wt_top_real head head_ref head_ref_status status_output dirty children marker child_meta
  CHECKPOINT_LINES=()
  [ -n "$WT" ] || die "task $ID has no recorded worktree; refusing to relaunch without a recorded local copy to preserve"
  [ -d "$WT" ] || die "task $ID's recorded worktree $WT is missing; refusing to relaunch and lose track of its work"
  wt_real=$(cd "$WT" 2>/dev/null && pwd -P) || die "task $ID's recorded worktree $WT cannot be resolved"
  if [ "$KIND" = host ] || [ "$(fm_meta_get "$META" installation_audit)" = 1 ]; then
    [ ! -L "$DATA/$ID" ] && [ ! -L "$DATA/$ID/work" ] &&
      [ "$wt_real" = "$(cd "$DATA/$ID" && pwd -P)/work" ] && [ ! -e "$WT/.git" ] ||
      die "task $ID has invalid host scratch; refusing relaunch"
    return
  fi
  wt_top=$(git -C "$WT" rev-parse --show-toplevel 2>/dev/null) \
    || die "task $ID's recorded worktree $WT is not a git worktree; refusing to relaunch without a checkout whose unlanded work can be accounted for"
  wt_top_real=$(cd "$wt_top" 2>/dev/null && pwd -P) || wt_top_real=$wt_top
  [ "$wt_real" = "$wt_top_real" ] \
    || die "task $ID's recorded worktree $WT is not a worktree root (root is $wt_top); refusing to relaunch against an ambiguous checkout"
  if head=$(git -C "$WT" rev-parse --verify HEAD 2>/dev/null); then
    :
  elif head_ref=$(git -C "$WT" symbolic-ref -q HEAD 2>/dev/null); then
    if git -C "$WT" show-ref --verify --quiet "$head_ref" 2>/dev/null; then
      die "task $ID's worktree HEAD exists but cannot be resolved; refusing to relaunch from an unreadable checkout"
    else
      head_ref_status=$?
      [ "$head_ref_status" -eq 1 ] \
        || die "task $ID's worktree HEAD cannot be inspected; refusing to relaunch from an unreadable checkout"
      head=unborn
    fi
  else
    die "task $ID's worktree HEAD cannot be inspected; refusing to relaunch from an unreadable checkout"
  fi
  status_output=$(git -C "$WT" status --porcelain 2>/dev/null) \
    || die "task $ID's worktree status cannot be inspected; refusing to relaunch without accounting for local changes"
  if [ -n "$status_output" ]; then
    dirty=yes
  else
    dirty=no
  fi
  CHECKPOINT_LINES+=("worktree_head=$head" "worktree_dirty=$dirty")
  if [ "$KIND" = secondmate ]; then
    # A secondmate's own crewmates outlive its relaunch: they run in their own
    # endpoints, and the relaunched secondmate reconciles them from its home's
    # durable records at startup. The checkpoint proves those records are
    # readable BEFORE the agent stops, so a relaunch can never strand child
    # work behind an unreadable home.
    marker=$(cat "$WT/.fm-secondmate-home" 2>/dev/null || true)
    [ "$marker" = "$ID" ] \
      || die "task $ID's home $WT is not marked as its own seeded secondmate home (marker: ${marker:-none}); refusing to relaunch"
    # Do not walk state/ with find(1): watcher scratch files can vanish
    # mid-scan and make find fail even when every child *.meta is readable.
    [ -d "$WT/state" ] && [ -r "$WT/state" ] && [ -x "$WT/state" ] \
      || die "secondmate $ID's home has no readable state directory, so its child work cannot be accounted for; refusing to relaunch"
    children=0
    for child_meta in "$WT/state"/*.meta; do
      if [ ! -e "$child_meta" ] && [ ! -L "$child_meta" ]; then
        continue
      fi
      if [ ! -f "$child_meta" ] || [ -L "$child_meta" ] \
         || ! cat "$child_meta" >/dev/null 2>&1; then
        die "secondmate $ID's child record $child_meta is not a readable regular file; refusing to relaunch"
      fi
      children=$((children + 1))
    done
    CHECKPOINT_LINES+=("children=$children")
  fi
}

# A resume delivers progress in the launch overlay without editing the durable
# brief, which may already have pending authority receipts bound to its bytes.
# A deliberate relaunch saves its progress separately from the authority-bound
# brief, or in the parent-side journal for a secondmate whose charter stays untouched.
record_note() {
  local stamp inbox_q instructions
  [ -n "$NOTE" ] || return 0
  stamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  case "$KIND" in
    ship|scout|host)
      instructions=$NOTE_FILE
      : > "$instructions" || die "could not prepare task $ID's progress note"
      {
        echo
        echo "## Progress note ($stamp)"
        echo
        echo "Continue from this saved progress note; the local copy and every"
        echo "uncommitted change are exactly as the previous worker left them."
        echo
        inbox_q=$(printf '%s' "$STATE/$ID.inbox" | sed "s/'/'\\\\''/g")
        echo "First, check your instruction inbox: list it with"
        echo "\`find '$inbox_q' -maxdepth 1 -name '*.msg' 2>/dev/null | sort -V\`, act on"
        echo "each message in numeric order, then mv each handled file into"
        echo "'$inbox_q/handled/'. A steer sent before the relaunch survives there."
        echo
        printf '%s\n' "$NOTE"
        echo
        python3 - "$STATE/$ID.jobs" <<'PYJOBS'
import json
from pathlib import Path
import sys

records = sorted(Path(sys.argv[1]).glob('*.json'))
if records:
    print('Existing task jobs (their records may have changed since this note):')
    for path in records:
        try:
            state = json.loads(path.read_text()).get('state', 'unknown')
        except (OSError, ValueError, AttributeError):
            state = 'unknown'
        if state not in ('pending', 'starting', 'running', 'done', 'failed'):
            state = 'unknown'
        print(f'- {path}: {state}')
    print('Read the current records and logs before starting work that may already be running.')
PYJOBS
        echo
        echo "This is the replacement session; the relaunch is already complete."
        echo "After checking the inbox, continue the pending work from the note."
        echo "Any earlier wait in this note or a paused status for this handoff request"
        echo "or this relaunch is satisfied by the replacement now running."
        echo "Do not wait for another handoff request before continuing."
        echo "Keep all other explicit task holds and unresolved decisions in force."
      } >> "$instructions" \
        || die "could not prepare task $ID's progress note"
      cat "$instructions" >> "$DATA/$ID/progress-notes.md" \
        || die "could not preserve task $ID's progress note history"
      ;;
    *) printf '%s\n' "$NOTE" > "$NOTE_FILE" ;;
  esac
}

control_backlog_preflight() {
  local FM_BACKLOG_WAIT_ON_WORK_BUSY=0
  case "$VERB" in resume|relaunch) FM_BACKLOG_WAIT_ON_WORK_BUSY=1 ;; esac
  # shellcheck source=bin/fm-tasks-axi-lib.sh
  . "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
  # shellcheck source=bin/fm-backlog-transition-lib.sh
  . "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
  fm_backlog_dispatch_preflight "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}" "$DATA" "$STATE" "$KIND" "$ID" 1
}

reserve_relaunch_presentation() {
  local session lock_path
  [ "$BACKEND" = herdr ] && [ "$KIND" != secondmate ] || return 0
  fm_backend_source herdr || return 1
  session=${T%%:*}
  fm_backend_herdr_relaunch_uses_projection "$session" "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}" "$STATE" "$ID" || return 0
  # A stopped server can still restore the recorded pane on relaunch.
  fm_backend_herdr_server_ensure "$session" || return 1
  lock_path=$(fm_backend_herdr_presentation_session_lock_path "$session") || return 1
  # Another relaunch holds the lock through its whole replacement, minutes on
  # a loaded host, so contention is a retry rather than a failure.
  fm_lock_acquire_wait_max "$lock_path" 5 || return 75
  RELAUNCH_PRESENTATION_LOCK=$lock_path
  [ "$(fm_backend_herdr_presentation_session_lock_path "$session")" = "$lock_path" ]
}

# The dead-worker watcher supplies generic recovery instructions. Recover
# the original handoff before the next transaction replaces its journal.
# The busy token retires at exit, but the launch token survives until a
# replacement actually publishes. Never carry a note across that boundary.
restore_failed_relay_note() {
  local launch gen raw saved checkpoint
  [ "$RELAUNCH_IF_DEAD" = 1 ] && [ "$KIND" != secondmate ] &&
    [ -f "$JOURNAL" ] && [ ! -L "$JOURNAL" ] &&
    [ -f "$META_PRIOR" ] && [ ! -L "$META_PRIOR" ] &&
    [ -f "$NOTE_FILE" ] && [ ! -L "$NOTE_FILE" ] || return 0
  launch=$(fm_backend_meta_exact_value "$META" spawn_gen) || return 0
  [ "$(fm_backend_meta_exact_value "$META_PRIOR" spawn_gen)" = "$launch" ] &&
    [ "$(fm_backend_meta_exact_value "$JOURNAL" task)" = "$ID" ] &&
    [ "$(fm_backend_meta_exact_value "$JOURNAL" phase)" = failed:launching ] &&
    [ "$(fm_backend_meta_exact_value "$JOURNAL" rollback)" = prior-record-kept ] &&
    [ "$(fm_backend_meta_exact_value "$JOURNAL" endpoint)" = "$T" ] &&
    [ "$(fm_backend_meta_exact_value "$JOURNAL" worktree)" = "$WT" ] || return 0
  if grep -q '^relay_generation=' "$JOURNAL"; then
    gen=$(fm_backend_meta_exact_value "$JOURNAL" relay_generation) || return 0
  else
    # Earlier releases only recorded the generation in the prior metadata.
    gen=$(fm_backend_meta_exact_value "$META_PRIOR" busy_gen) || return 0
  fi
  fm_busy_token_valid "$gen" || return 0
  raw="$DATA/$ID/relay-note-$gen.md"
  [ -f "$DATA/$ID/relay-request-$gen" ] && [ -f "$raw" ] && [ ! -L "$raw" ] || return 0
  saved=$(cat "$raw") || return 0
  checkpoint=$(cat "$NOTE_FILE") || return 0
  [[ "$saved" =~ [^[:space:]] ]] &&
    [[ "$checkpoint"$'\n\n' = *$'\n\n'"$saved"$'\n\n'* ]] || return 0
  RECOVERED_RELAY_GEN=$gen
  [[ "$NOTE" = *"$saved"* ]] || NOTE="$saved"$'\n\n'"$NOTE"
}

verify_live_relaunch_route() {
  local activity reason='presentation binding'
  [ -n "$RELAUNCH_PRESENTATION_LOCK" ] || return 0
  activity=$(agent_state) || return 1
  case "$activity" in
    dead|missing) return 0 ;; # Nothing to stop. The launch owner proves absence.
    alive) ;;
    *) die "task $ID has no verified Herdr agent state for relaunch" ;;
  esac
  if ! fm_backend_validate_task_endpoint "$META" "$ID" >/dev/null ||
    [ "$FM_BACKEND_VALIDATED_BACKEND" != herdr ] || [ "$FM_BACKEND_VALIDATED_TARGET" != "$T" ] ||
    [ "$(fm_backend_meta_exact_value "$META" worktree)" != "$WT" ] ||
    { [ -n "$RELAY_GENERATION" ] && [ "$(fm_backend_meta_exact_value "$META" busy_gen)" != "$RELAY_GENERATION" ]; }; then
    die "task $ID changed while reserving its Herdr relaunch route"
  fi
  if RELAUNCH_HERDR_ROUTE=$(fm_backend_herdr_handoff_route "${T%%:*}" "$STATE/$ID.herdr-presentation" "$ID" "$META" "$T"); then
    [ -n "$RELAUNCH_HERDR_ROUTE" ] || return 1
    return 0
  else
    [ "$?" != 2 ] || reason='presentation parent'
  fi
  echo "deferred: Herdr relaunch cannot verify $reason for $ID before exit; the worker keeps running" >&2
  return 75
}

do_relaunch() {
  fm_diag_flow_step prepare 2>/dev/null || :
  local exit_result state note_line presentation_rc
  local FM_BACKLOG_WORK_BUSY_WAITED=0
  local -a spawn_args

  if [ "$VERB" = relaunch ]; then
    case "$(fm_meta_get "$STATE/$ID.parked" park_cause)" in
      codex-weekly-quota) die "task $ID is parked for Codex weekly quota; use resume when the balance recovers" ;;
      work-plan-alignment) die "task $ID is parked for plan alignment; use resume after checking alignment" ;;
    esac
  fi
  require_state_verified_backend relaunch
  resolve_relaunch_profile
  fm_quota_admit_replacement "$STATE" "$TARGET_HARNESS" "$ID" || return $?

  case "$KIND" in
    ship|scout|host)
      RELAUNCH_BRIEF="$DATA/$ID/brief.md"
      [ -f "$RELAUNCH_BRIEF" ] \
        || die "task $ID has no instructions at $RELAUNCH_BRIEF; refusing to relaunch a worker with nothing to work from"
      [ "$NOTE_SET" = 1 ] && [ -n "$NOTE" ] \
        || die "relaunch of a $KIND task requires --note (or --note-file): the replacement worker inherits the local copy but none of the conversation, so it must be told what happened"
      ;;
    secondmate)
      # The charter in the secondmate's own home is its instruction source and
      # stays untouched.
      RELAUNCH_BRIEF=
      ;;
    *)
      die "task $ID records kind '$KIND', which has no defined relaunch shape"
      ;;
  esac

  if [ -n "$NOTE" ]; then
    note_line="note_file=$NOTE_FILE"
  else
    note_line="note=none"
  fi
  # Refuse a replacement that cannot be dispatched before stopping its owner.
  if ! control_backlog_preflight; then
    if relay_plan_refused; then
      park_relay_alignment
      return $?
    fi
    relay_blocked_refused || return 1
    park_relay_blocked
    return $?
  fi
  safe_checkpoint
  presentation_rc=0
  reserve_relaunch_presentation || presentation_rc=$?
  if [ "$presentation_rc" -eq 75 ]; then
    echo "deferred: Herdr relaunch could not acquire its presentation lock for $ID before stopping the agent; another relaunch holds it and the agent keeps running" >&2
    exit 75
  fi
  [ "$presentation_rc" -eq 0 ] ||
    die "Herdr relaunch could not acquire its presentation lock for $ID before stopping the agent; retry when the session is available"
  verify_live_relaunch_route || return $?
  restore_failed_relay_note
  cp -p "$META" "$META_PRIOR" || die "could not preserve task $ID's durable record before relaunching"
  RELAUNCH_ACTIVE=1
  journal_write checkpoint ${CHECKPOINT_LINES[@]+"${CHECKPOINT_LINES[@]}"} "$note_line"
  fm_diag_flow_step checkpoint 2>/dev/null || :

  record_note
  journal_write noted ${CHECKPOINT_LINES[@]+"${CHECKPOINT_LINES[@]}"} "$note_line"

  journal_write stopping ${CHECKPOINT_LINES[@]+"${CHECKPOINT_LINES[@]}"} "$note_line"
  fm_diag_flow_step stop-agent 2>/dev/null || :
  if [ "$VERB" = resume ] && [ "$(fm_meta_get "$STATE/$ID.parked" park_phase)" = parked ]; then
    exit_result=parked
  else
    exit_result=$(do_exit)
  fi
  journal_write exited ${CHECKPOINT_LINES[@]+"${CHECKPOINT_LINES[@]}"} "$note_line" "exit_result=$exit_result"

  # The launch owner (fm-spawn --relaunch) clears the previous incarnation's
  # per-task harness wiring before arming the new one, so nothing to do here.
  RELAUNCH_TX="${BASHPID:-$$}.$(date -u +%Y%m%dT%H%M%SZ).$RANDOM"
  journal_write launching ${CHECKPOINT_LINES[@]+"${CHECKPOINT_LINES[@]}"} "$note_line"
  fm_diag_flow_step launch 2>/dev/null || :
  spawn_args=("$ID" --relaunch --harness "$TARGET_HARNESS" --model "$TARGET_MODEL" --effort "$TARGET_EFFORT")
  if FM_CONTROL_RESUME_SESSION="${RESUME_SESSION:-}" FM_CONTROL_RELAUNCH_TX="$RELAUNCH_TX" FM_CONTROL_RELAUNCH_VERB="$VERB" \
      FM_CONTROL_QUOTA_RESUME="${FM_CONTROL_QUOTA_RESUME:-0}" \
      FM_CONTROL_RELAUNCH_PRESENTATION="${RELAUNCH_PRESENTATION_LOCK:-off}" \
      FM_CONTROL_HERDR_ROUTE="$RELAUNCH_HERDR_ROUTE" \
      "$SCRIPT_DIR/fm-spawn.sh" "${spawn_args[@]}" >/dev/null; then
    RELAUNCH_META_PUBLISHED=1
    fm_diag_flow_step confirm 2>/dev/null || :
    # $T was resolved from the record before the launch. When the recorded
    # endpoint was gone, the launch owner created a fresh one and republished
    # the record pointing at it, so every postcondition below must be read from
    # the endpoint the task now HAS, not the one it had. Re-resolving through
    # the same shared validation is what makes that safe: a record that no
    # longer passes it refuses here rather than leaving this transaction
    # polling an address nothing owns.
    # stdout is dropped (it is only the resolved target), but the refusal on
    # stderr names the exact row that failed - and in this one branch the record
    # was just rewritten by the launch owner, so that row is the whole
    # diagnostic. Let it through rather than dying with nothing to act on.
    if fm_backend_validate_task_endpoint "$META" "$ID" >/dev/null \
       && [ -n "$FM_BACKEND_VALIDATED_TARGET" ]; then
      T=$FM_BACKEND_VALIDATED_TARGET
    else
      die "the replacement agent for $ID was launched, but task $ID's republished record no longer passes endpoint validation (the refusal above names the row), so this transaction cannot say which endpoint to confirm it on; reconcile $META before any further control action"
    fi
  else
    local launch_rc=$?
    [ "$(fm_meta_get "$META" control_relaunch_tx)" != "$RELAUNCH_TX" ] \
      || RELAUNCH_META_PUBLISHED=1
    # Work controls run again before delivery. If the plan changed after
    # the old agent stopped, reconcile only an unpublished replacement.
    if [ -n "$RELAY_GENERATION" ] && [ "$RELAUNCH_META_PUBLISHED" = 0 ] &&
       ! control_backlog_preflight && relay_plan_refused; then
      relaunch_rollback
      park_relay_alignment
      return $?
    fi
    if [ "$RELAUNCH_META_PUBLISHED" = 0 ] && {
      [ "${FM_CONTROL_QUOTA_RESUME:-0}" = 1 ] ||
        { [ "$VERB" = resume ] && [ "$launch_rc" = 75 ] && fm_task_parking_confirmed "$STATE/$ID.parked"; }
    }; then
      case "$launch_rc" in
        75|78)
          journal_write deferred "parked=retained" || return 1
          RELAUNCH_ACTIVE=0
          return "$launch_rc" ;;
      esac
    fi
    die "the replacement agent for $ID could not be launched on $TARGET_HARNESS"
  fi

  state=$(wait_agent_state "$LAUNCH_WAIT" alive) || {
    die "the replacement agent for $ID did not come up within ${LAUNCH_WAIT}s (endpoint reads '$state')"
  }
  RELAUNCH_AGENT_CONFIRMED=1

  journal_write complete ${CHECKPOINT_LINES[@]+"${CHECKPOINT_LINES[@]}"} "$note_line" "exit_result=$exit_result"
  RELAUNCH_ACTIVE=0
  echo "relaunched $ID harness=$TARGET_HARNESS from=$PRIOR_RECORDED_HARNESS model=$TARGET_MODEL effort=$TARGET_EFFORT backend=$BACKEND endpoint=$T worktree=$WT"
}

# shellcheck source=bin/fm-worker-parking-lib.sh
. "$SCRIPT_DIR/fm-worker-parking-lib.sh"

# --- verbs ------------------------------------------------------------------

case "$VERB" in
  interrupt|exit|relaunch|park)
    fm_lavish_in_use_refuse "$FM_HOME" "$STATE" "$ID" "$VERB" || exit 1
    ;;
esac

case "$VERB" in
  interrupt)
    state=$(agent_state)
    case "$state" in
      alive) ;;
      unverified)
        # No recovery-grade classifier on this backend. Interrupt is
        # non-destructive and its endpoint-existence postcondition is still
        # real, so it proceeds - the printed proof names exactly what was
        # verified rather than implying more.
        ;;
      dead|missing) die "no agent is running at task $ID's recorded endpoint (state: $state); there is nothing to interrupt" ;;
      *) die "task $ID's endpoint reads '$state' rather than a positively classified state; refusing to send a lifecycle key into an unattributed endpoint" ;;
    esac
    proof=$(do_interrupt)
    echo "interrupt-delivered $ID harness=$HARNESS backend=$BACKEND verified=$proof"
    ;;
  exit)
    result=$(do_exit)
    echo "$result $ID harness=$HARNESS backend=$BACKEND endpoint=$T worktree=$WT"
    ;;
  relaunch)
    if [ -n "$RELAY_GENERATION" ]; then
      [ ! -e "$STATE/$ID.parked" ] && [ "$(fm_meta_get "$META" busy_gen)" = "$RELAY_GENERATION" ] ||
        die 'relay generation is no longer eligible'
      [ -f "$DATA/$ID/relay-request-$RELAY_GENERATION" ] ||
        die 'relay handoff was not requested for this generation'
      NOTE=$(cat "$DATA/$ID/relay-note-$RELAY_GENERATION.md") || die 'relay handoff note is unavailable'
      [[ "$NOTE" =~ [^[:space:]] ]] || die 'relay handoff note is empty'
      NOTE_SET=1
    fi
    if [ "$RELAUNCH_IF_DEAD" = 1 ]; then
      # Recheck under the control lock so a recovered agent is never stopped.
      case "$(agent_state)" in dead|missing) ;; *) die "task $ID is no longer confirmed dead" ;; esac
      # shellcheck source=bin/fm-classify-lib.sh
      . "$SCRIPT_DIR/fm-classify-lib.sh"
      current=$(last_status_line "$STATE/$ID.status")
      case "$(status_line_verb "$current")" in done|failed) die "task $ID is no longer eligible for automatic relaunch" ;; esac
      current=$(status_current_line "$STATE/$ID.status" "$KIND")
      case "$(status_line_verb "$current")" in
        done|failed|needs-decision|captain-held) die "task $ID is no longer eligible for automatic relaunch" ;;
        paused) until=$(status_paused_until "$current") && [ "$(date +%s)" -lt "$until" ] && die "task $ID is waiting until $until" ;;
      esac
    fi
    do_relaunch
    ;;
  park) do_park ;;
  resume) do_resume ;;
esac
