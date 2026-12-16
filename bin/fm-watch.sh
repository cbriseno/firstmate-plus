#!/usr/bin/env bash
# Firstmate watcher.
# Usage: FM_HOME=<home> [FM_STATE_OVERRIDE=<state>] bash bin/fm-watch.sh
# Internal --refresh-usage runs a bounded, single-owner usage update off the poll path.
# The poll loop and native transition path share one delivery gate: wake the
# primary only while a durable event still requires action from that actor.
# Blockers, failures, captured messages, actual endpoint or delivery failures,
# eligible dispatch opportunities, open decisions and results retain immediate
# delivery. A Codex primary keeps informational batches local and reviews a
# verified idle worker once per completed turn and task revision. Declared waits, routine
# progress, healthy heartbeat/re-arm/relay events, successful automatic closes,
# maintenance observations share the fleet-wide batch owned by
# fm-push-transition-lib.sh. That owner also defines FM_INFO_SUMMARY_SECS.
# Unknown or unreadable events remain actionable; notification never consumes
# queue rows, whose sequence-bound acknowledgement belongs to fm-wake-drain.sh.
#
# Printed reason prefixes remain signal:, stale:, check:, and heartbeat.
# The watcher queues before advancing its status/transition suppression marker.
# A live test attempt gets one notice when local execution stops or the remote
# attachment loses verification. FM_TEST_STALL_SECS changes the positive
# threshold (default 600 seconds, with a two-heartbeat minimum remotely).
# FM_TEST_STALL_POLL_SECS changes the sampling interval (default 30 seconds).
# No wake automatically interrupts, discards, or restarts ordinary worker work.
# Steering-inbox retry/recovery is owned by fm-task-inbox-lib.sh; secondmate
# recovery by fm-secondmate-liveness-lib.sh; process capture by fm-procevent.sh.
# Below, each producer owns the evidence for its event, not a second wake policy.
# The existing wedge/declaration probes retain their own tuning and markers.
# Unresolved obligations are rechecked after 300 seconds by default. Set
# config/obligation-seconds to a positive whole number, or override it for a
# watcher with FM_OBLIGATION_SECONDS. The producer rechecks the live condition.
# FM_WORKER_CLOSE_TIMEOUT_SECS bounds each automatic close (default 300).
# Completion reports a live pass without progress independently of inventory.
#
# The singleton permits one watcher per home. A live holder past the shared
# hard stall bound is identity-verified before TERM/replacement; a surviving
# holder refuses takeover. Removed home, state or bin directories end this
# process only. Watcher continuity and actor ownership are documented in
# docs/watcher-continuity.md. Runtime tunables are declared beside their defaults.
set -u

SCRIPT_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
OWNED_WAIT_SCRIPT="$SCRIPT_DIR/fm_owned_wait.py"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
if [ -e "$FM_HOME/.fm-lab-home" ] || [ -L "$FM_HOME/.fm-lab-home" ]; then
  # shellcheck source=bin/fm-gate-refuse-lib.sh
  . "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
  fm_lab_maintenance_env "$FM_HOME" "${SCRIPT_DIR%/bin}" || exit 1
fi
mkdir -p "$STATE"
if [ "${1:-}" = --refresh-usage ]; then
  # shellcheck source=/dev/null # Canonical lint root, already reached by the poll.
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  usage_lock="$STATE/.watch-usage-refresh.lock"
  fm_lock_try_acquire "$usage_lock" || exit 0
  trap 'fm_lock_release "$usage_lock"' EXIT
  trap 'exit 143' TERM
  # shellcheck source=bin/fm-diag.sh
  . "$SCRIPT_DIR/fm-diag.sh" 2>/dev/null || :
  declare -F fm_diag_stage_begin >/dev/null && fm_diag_stage_begin watcher-stage usage
  usage_rc=0
  python3 -B "$SCRIPT_DIR/fm_task_usage.py" refresh-active "$STATE" "${FM_DATA_OVERRIDE:-$FM_HOME/data}" || usage_rc=$?
  declare -F fm_diag_stage_end >/dev/null && fm_diag_stage_end "$usage_rc"
  exit 0
fi
# A home that never existed (a state-only test fixture) is not a home that
# disappeared, so the per-poll home-gone exit below applies only when it did.
WATCH_HOME_EXISTED=0
[ ! -d "$FM_HOME" ] || WATCH_HOME_EXISTED=1

# The native event fast-path and only its true dependencies have one narrow
# production owner. The Herdr event-wait smoke test consumes this same owner
# without sourcing the entire watcher graph.
# The shared transition owner is a canonical lint root itself. Stop duplicate
# source-graph expansion here: following its backend graph from this large
# runtime needlessly spends per-root CI lint memory while adding no uncovered file.
# shellcheck source=/dev/null
. "$SCRIPT_DIR/fm-push-transition-lib.sh"
# shellcheck source=/dev/null # Canonical lint root.
. "$SCRIPT_DIR/fm-task-dependency-lib.sh"
# shellcheck source=bin/fm-platform-lib.sh
. "$SCRIPT_DIR/fm-platform-lib.sh"
# shellcheck source=bin/fm-obligation-lib.sh
. "$SCRIPT_DIR/fm-obligation-lib.sh"
# shellcheck source=bin/fm-local-review-lib.sh
. "$SCRIPT_DIR/fm-local-review-lib.sh"
# shellcheck source=bin/fm-supervision-lib.sh
. "$SCRIPT_DIR/fm-supervision-lib.sh"
# shellcheck source=bin/fm-diag.sh
. "$SCRIPT_DIR/fm-diag.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# Only for the arm-time check on FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS below;
# the per-cycle reconcile itself runs as a separate process.
# shellcheck source=bin/fm-procevent-lib.sh
. "$SCRIPT_DIR/fm-procevent-lib.sh"
# Single owner of durable merge-outcome publication, shared with
# bin/fm-pr-merge.sh so self and poll origins use the same role-routed outcome.
# The watcher still owns immediate delivery of its actionable poll result and
# poll retirement.
# This library is a canonical lint root in its own right, and it reaches the
# wake queue, PR identity, and secondmate parent libraries. Keep it an analysis
# boundary here for the same reason as the transition and inbox owners above and
# below: following its graph from this large runtime needlessly spends per-root
# CI lint memory while adding no uncovered file.
# shellcheck source=/dev/null
. "$SCRIPT_DIR/fm-merge-outcome-lib.sh"
# The durable merge-authority owner is shared with bin/fm-pr-merge.sh. The
# watcher consumes only its identity-bound record after a poll observes landing.
# shellcheck source=/dev/null
. "$SCRIPT_DIR/fm-merge-authority-lib.sh"
# shellcheck source=bin/fm-x-lib.sh
. "$SCRIPT_DIR/fm-x-lib.sh"
# shellcheck source=bin/fm-check-lib.sh
. "$SCRIPT_DIR/fm-check-lib.sh"
# Parent-owned secondmate missed-report guards: durable pending-reply
# expectations created by fm-send on marked secondmate requests. The tick is
# cheap when no records exist and never scrapes secondmate conversation.
# shellcheck source=bin/fm-pending-reply-lib.sh
. "$SCRIPT_DIR/fm-pending-reply-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# Steering-inbox loss detection: bin/fm-task-inbox-lib.sh owns the record,
# doorbell, re-ring ladder, and unavailable-endpoint contracts; this watcher
# supplies their live endpoint and busy checks plus wake emission
# (inbox_steer_check below).
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$SCRIPT_DIR/fm-task-inbox-lib.sh"
# shellcheck source=bin/fm-primary-wake-lib.sh
. "$SCRIPT_DIR/fm-primary-wake-lib.sh"
# The away-posture record (state/.afk-contract) is the posture in both the
# attended and the afk session; bin/fm-afk-contract.sh owns its schema and its
# away-or-quiet reading, which is all this watcher reads (away_record_present
# below).
# shellcheck source=bin/fm-afk-contract.sh
. "$SCRIPT_DIR/fm-afk-contract.sh"
# Persistent-secondmate endpoint liveness: the shared probe/relaunch library is
# the same one bin/fm-bootstrap.sh's session-start sweep drives, so ordinary
# supervision recovers a positively dead or missing mate through the identical
# guarded path. The watcher contributes only the cadence, the relaunch bound,
# and wake emission (secondmate_liveness_tick below).
# shellcheck source=/dev/null # Analyzed separately as a canonical lint root.
. "$SCRIPT_DIR/fm-secondmate-liveness-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-project-capacity-lib.sh
. "$SCRIPT_DIR/fm-project-capacity-lib.sh"
# shellcheck source=bin/fm-autodispatch-pause-lib.sh
. "$SCRIPT_DIR/fm-autodispatch-pause-lib.sh"
# shellcheck source=bin/fm-dispatch-wait-lib.sh
. "$SCRIPT_DIR/fm-dispatch-wait-lib.sh"
# shellcheck source=bin/fm-quota-axi-lib.sh
. "$SCRIPT_DIR/fm-quota-axi-lib.sh"
# shellcheck source=bin/fm-host-task-lib.sh
. "$SCRIPT_DIR/fm-host-task-lib.sh"
# shellcheck source=bin/fm-spawn-argv-lib.sh
. "$SCRIPT_DIR/fm-spawn-argv-lib.sh"

# shellcheck source=bin/fm-supervisor-target-lib.sh
. "$SCRIPT_DIR/fm-supervisor-target-lib.sh"

WATCH_LOCK="$STATE/.watch.lock"
WATCH_PATH="$SCRIPT_DIR/fm-watch.sh"
WATCHER_DOWNTIME_MARKER="$STATE/.watcher-down"
# The singleton-lock acquisition, EXIT trap, and the blocking supervision loop
# all live below the source guard at the very bottom of this file (see "Main
# entry"). Sourcing this file for unit tests therefore loads the functions -
# including the event-wait splice below - and returns before acquiring the lock
# or starting the loop. Running it as a script executes the runtime exactly as
# before, byte-for-byte.

# Portable stat. macOS (BSD) stat uses `-f <fmt>`; Linux (GNU) stat uses `-c <fmt>`.
# Do NOT use the `stat -f <fmt> ... || stat -c <fmt> ...` fallback form: on Linux
# `stat -f` is *filesystem* stat and writes a partial filesystem dump ("File: ...",
# "Blocks: ...") to stdout before failing, so the fallback's correct output gets
# appended to that garbage. Arithmetic under `set -u` then aborts on the stray
# token (e.g. the word "File" read as an unset variable), which silently kills the
# watcher mid-cycle. Detect the platform once and pick the right form.
# On Darwin, call /usr/bin/stat rather than PATH-resolved stat so GNU coreutils
# cannot shadow the BSD `-f` syntax.
if [ "$(uname)" = Darwin ]; then
  stat_mtime() { /usr/bin/stat -f %m "$1" 2>/dev/null; }        # epoch seconds of mtime
else
  stat_mtime() { stat -c %Y "$1" 2>/dev/null; }
fi
# bin/fm-classify-lib.sh owns status reported-state signatures and presentation
# markers, while bin/fm-wake-lib.sh owns their wake-facing routing, the legacy
# turn-ended signature, annotation staleness checks, and guarded bookkeeping writes.

POLL=${FM_POLL:-15}                   # seconds between cycles
# The liveness beacon is touched once per cycle, immediately before the
# terminal wait below (event_wait_or_sleep) as well as at the top of the next
# one, so a healthy cycle's beacon can legitimately age up to POLL seconds
# between touches. fm_poll_derived_grace (bin/fm-wake-lib.sh, already sourced
# transitively above) is the single owner of the max(300, poll+60)
# derivation - see docs/turnend-guard.md "Guard grace and the poll cadence".
# This recomputes the library default above now that the real configured
# POLL is known.
WATCHER_STALE_GRACE=${FM_WATCHER_STALE_GRACE:-${FM_GUARD_GRACE:-$(fm_poll_derived_grace "$POLL")}}
# Hard bound on a live holder's beacon age. Under it a re-arm refuses and asks
# for inspection (the grace above); at or past it the re-arm evicts the holder
# instead, because a watcher whose beacon has stalled that long is not polling
# and nothing else would ever replace it (evict_stalled_holder below).
# fm_watcher_stall_bound (bin/fm-wake-lib.sh) owns the derivation, shared with
# the arm that follows this watcher.
WATCHER_STALL_BOUND=$(fm_watcher_stall_bound "$POLL")
HEARTBEAT=${FM_HEARTBEAT:-600}        # base seconds between heartbeat scans
HEARTBEAT_MAX=${FM_HEARTBEAT_MAX:-7200}  # heartbeat backoff cap
CHECK_INTERVAL=${FM_CHECK_INTERVAL:-300}  # seconds between *.check.sh sweeps
CHECK_TIMEOUT=${FM_CHECK_TIMEOUT:-30}     # seconds allowed per *.check.sh
WORKER_CLOSE_TIMEOUT=${FM_WORKER_CLOSE_TIMEOUT_SECS:-}
# Longest the process-event and Lavish coverage scan may wait while none of its
# inputs changed (watcher_events_due); a change in them starts it sooner.
EVENTS_INTERVAL=${FM_EVENTS_INTERVAL:-60}
case "$EVENTS_INTERVAL" in
  ''|*[!0-9]*|0) EVENTS_INTERVAL=60 ;;
esac
# Seconds between detached lane-capacity publications; bin/fm-capacity.sh's
# header owns the variable and its default.
LANE_CAPACITY_PUBLISH_INTERVAL=${FM_LANE_CAPACITY_PUBLISH_INTERVAL:-300}
case "$LANE_CAPACITY_PUBLISH_INTERVAL" in
  ''|*[!0-9]*) LANE_CAPACITY_PUBLISH_INTERVAL=300 ;;
esac
HOME_SUMMARY_INTERVAL=${FM_HOME_SUMMARY_INTERVAL:-300}
case "$HOME_SUMMARY_INTERVAL" in
  ''|*[!0-9]*|0) HOME_SUMMARY_INTERVAL=300 ;;
esac
SIGNAL_GRACE=${FM_SIGNAL_GRACE:-30}   # seconds to linger after a signal so trailing
                                      # signals (a status write, then the same turn's
                                      # turn-end hook) coalesce into one wake
TURN_END_SETTLE_SECS=300              # bounded rechecks for an incomplete turn end
SIGNAL_DELIVERY_MARGIN=5              # seconds a checkpoint's bound leaves to
                                      # classify and queue a pending signal
CLEANUP_LOCK_BOUND=${FM_WATCHER_CLEANUP_LOCK_BOUND:-2}  # seconds EXIT cleanup may
                                      # wait on the downtime-marker lock; a live
                                      # foreign holder must not strand a TERM'd
                                      # watcher inside its own trap
case "$CLEANUP_LOCK_BOUND" in
  ''|*[!0-9]*) CLEANUP_LOCK_BOUND=2 ;;
  *) CLEANUP_LOCK_BOUND=$((10#$CLEANUP_LOCK_BOUND)) ;;
esac
[ "$CLEANUP_LOCK_BOUND" -gt 0 ] || CLEANUP_LOCK_BOUND=2
TURNEND_CHURN_ABSORB_SECS=${FM_TURNEND_CHURN_ABSORB_SECS:-900}  # longest a task's
                                      # bare turn-ends may be deferred on pane-churn
                                      # evidence alone (signal_turnend_panes_churned)
# Busy state is decided by the semantic contract in bin/fm-busy-lib.sh, which
# is the single owner of per-harness sources, source attribution, and the one
# remaining rendered-text fallback (Grok only).
# Every publisher uses watch_event_append; wake rechecks the same live predicate.
STALE_ESCALATE_SECS=${FM_STALE_ESCALATE_SECS:-240}  # idle secs before a provably-working stale escalates as a possible wedge
# A busy pane is unconditional proof of liveness with no built-in duration bound,
# so a hung foreground call can remain hidden even while its rendered busy
# footer changes every poll. BUSY_TURN_MAX_SECS bounds how long any busy pane
# may go without a completed turn or explicit native-harness progress (the
# marker-selection contract is in busy_turn_over_age below). Once this bound
# is crossed, busy_turn_over_age routes the pane through
# busy_turn_bound_check, which hands a crossed bound to the same
# STALE_ESCALATE_SECS-paced wedge_timer_check used for a provably-working
# non-busy stale - so it escalates via the existing stale reason, escalation
# counter, and demand-deep-inspection marker for human inspection only, never an
# automatic interrupt, signal, or restart - unless the crew declared the wait
# itself, which takes the long pause cadence instead. Set generously above
# any legitimate interval without observable progress, including silent long
# tool calls, builds, or test runs.
BUSY_TURN_MAX_SECS=${FM_BUSY_TURN_MAX_SECS:-3600}
# A local secondmate's foreign queue is checked on every poll, but only after this
# bounded interval with no drain progress can it produce a parent notification.
# A healthy mate drains its queue between turns, not inside one, so this default
# sits above a real turn; it is only the backstop behind the active-turn gate in
# secondmate_wake_stall_tick, never a substitute for it.
SECONDMATE_WAKE_STALL_SECS=${FM_SECONDMATE_WAKE_STALL_SECS:-}
case "$SECONDMATE_WAKE_STALL_SECS" in ''|*[!0-9]*|0) SECONDMATE_WAKE_STALL_SECS=180 ;; esac
# Secondmate ENDPOINT liveness (distinct from the wake-loop stall observation
# above): on this cadence the watcher probes each registered mate's recorded
# endpoint through fm-secondmate-liveness-lib.sh and relaunches only on the
# same recovery-grade `dead` or `missing` verdicts the session-start sweep
# uses. The cadence survives watcher restarts via a state marker's mtime, so a
# relaunch wake cannot restart the probe into a tight loop.
SECONDMATE_LIVENESS_SECS=${FM_SECONDMATE_LIVENESS_SECS:-}
case "$SECONDMATE_LIVENESS_SECS" in ''|*[!0-9]*|0) SECONDMATE_LIVENESS_SECS=60 ;; esac
# Per-relaunch wall-clock bound, so a wedged spawn cannot stall the poll.
SECONDMATE_LIVENESS_TIMEOUT=${FM_SECONDMATE_LIVENESS_TIMEOUT:-}
case "$SECONDMATE_LIVENESS_TIMEOUT" in ''|*[!0-9]*|0) SECONDMATE_LIVENESS_TIMEOUT=120 ;; esac
# Relaunch bound: at most this many automatic attempts per window per mate,
# counted from the durable attempt ledger the shared library appends to. A mate
# that keeps dying past the bound wakes once and is parked until a probe reads
# it alive again, so a flapping endpoint cannot relaunch forever unseen.
SECONDMATE_LIVENESS_MAX_ATTEMPTS=${FM_SECONDMATE_LIVENESS_MAX_ATTEMPTS:-}
case "$SECONDMATE_LIVENESS_MAX_ATTEMPTS" in ''|*[!0-9]*|0) SECONDMATE_LIVENESS_MAX_ATTEMPTS=3 ;; esac
SECONDMATE_LIVENESS_WINDOW_SECS=${FM_SECONDMATE_LIVENESS_WINDOW_SECS:-}
case "$SECONDMATE_LIVENESS_WINDOW_SECS" in ''|*[!0-9]*|0) SECONDMATE_LIVENESS_WINDOW_SECS=3600 ;; esac
# A remote host off the route (powered off, booted into another system) holds
# each probe for the SSH connect timeout inside this pass, so after an
# unreachable probe the next one for that mate waits this long; any other
# answer restores the ordinary cadence. 0 probes it on the ordinary cadence.
SECONDMATE_UNREACHABLE_SECS=${FM_SECONDMATE_UNREACHABLE_SECS:-}
case "$SECONDMATE_UNREACHABLE_SECS" in ''|*[!0-9]*) SECONDMATE_UNREACHABLE_SECS=600 ;; esac
# A crew that declared a pause is idling on a known external wait, so its stale
# pane is absorbed rather than wedge-escalated.
# A captain-held or paused crew whose agent has confidently exited uses the same
# bounded cadence, while a live or ambiguously read agent surfaces on first sight
# and is then held to that same cadence; a secondmate earns the cadence on its
# declaration alone, because its endpoint liveness is deliberately never read
# (pause_state_class owns that split).
# These cases re-surface once for a recheck every PAUSE_RESURFACE_SECS - far
# longer than the wedge threshold, but finite so a forgotten wait cannot rot
# invisibly - except an item held for the captain while the away-posture record
# exists, which is never rechecked (away_record_present below).
PAUSE_RESURFACE_SECS=${FM_PAUSE_RESURFACE_SECS:-$FM_PAUSE_RESURFACE_SECS_DEFAULT}
# A declared wait that names WHEN it clears (`paused: ... until <UTC ISO 8601>`,
# status_paused_until in fm-classify-lib.sh) is condition-aware: it is not
# rechecked before that time, and it is rechecked once as soon as that time
# passes even when the flat cadence has not elapsed, then held to the cadence.
# Consecutive event-path failures (fm_backend_wait_transition returning 2 -
# connect/subscribe failure) before the push fast-path is disabled for the rest
# of this watcher process and the loop reverts to pure polling (report section
# 5c trigger 3: proven-unreliable-at-runtime). A watcher restart re-probes
# capability, so a transient herdr hiccup self-heals on the next cycle chain.
EVENT_CAP_FAIL_MAX=${FM_EVENT_CAP_FAIL_MAX:-3}
# Per-process memo for the push-capability probe (fm_backend_events_capable runs
# a ~220KB `herdr api schema` read, too heavy to repeat every poll). Keyed by
# "<backend>:<session>"; re-probed only when that key changes.
_event_cap_key=""
_event_cap_ok=0
_event_cap_fails=0

# afk_present: 0 while the away-mode flag exists. When set, the daemon wraps this
# watcher and owns triage, so the watcher must behave one-shot (enqueue + exit on
# every wake) and let the daemon classify - never absorb here, or the daemon's
# digest/injection layer would never see the wake.
afk_present() { [ -e "$STATE/.afk" ]; }

# away_record_present: 0 while an away record exists (the captain is away, in
# either supervision shape); quiet mode's record is a present captain, so it
# reads 1 (fm_afk_contract_away_present). "The away-posture record exists"
# below means this. While it exists an item held for the captain is never
# rechecked: there is nobody to answer it, the return brief lists it, and a
# recheck would only churn (the 2026-09-07 away-window audit counted hourly
# rechecks of captain-held items as pure noise). Declared external waits keep
# their condition-aware cadence in both postures.
away_record_present() { fm_afk_contract_away_present "$STATE"; }

# captain_held_silenced <status-line>: 0 when the line declares a captain-held
# transfer and an away record exists, so every stale path absorbs the pane
# silently instead of rechecking it.
captain_held_silenced() {  # <status-line>
  status_is_captain_held "$1" && away_record_present
}

hash_pane() {
  if command -v md5 >/dev/null 2>&1; then md5 -q; else md5sum | cut -d' ' -f1; fi
}

# window_is_busy: 0 (busy) iff the task's harness is PROVABLY working, through
# the semantic busy-state contract (bin/fm-busy-lib.sh). Only an exact busy
# verdict returns 0: idle, unknown, and dead all return 1, so a converted
# adapter whose semantic state is missing, malformed, stale, or unverified is
# treated as not-provably-working and surfaces rather than being absorbed.
# <tail40> is the same bounded capture already read for hashing and is passed
# into the contract's harness-scoped rendered-text checks: the Grok
# busy fallbacks and the launch-prompt backstop that keeps a launch pinned at
# its fm-spawn seed from reading as provably working.
# Retains WINDOW_BUSY_VERDICT so idle-pause triage reuses this same read.
window_is_busy() {  # <window> <tail40> [<observed-task>]
  local w=$1 tail40=$2 task=${3:-} meta verdict
  [ -n "$task" ] || task=$(window_to_task "$w" "$STATE")
  meta="$STATE/$task.meta"
  if [ -n "$task" ] && [ -f "$meta" ]; then
    verdict=$(fm_busy_classify_meta "$meta" "$task" "$STATE" "$tail40")
  else
    verdict=$(fm_busy_classify "$(window_backend "$w")" "$w" "$(window_harness "$w")" \
      "${task:-unknown}" "$STATE" "$tail40")
  fi
  WINDOW_BUSY_VERDICT=$verdict
  [ "${verdict%% *}" = busy ]
}

window_kind() {
  local meta kind=''
  if fm_backend_meta_for_window "$1" "$STATE" meta; then
    fm_meta_get "$meta" kind kind
    printf '%s\n' "${kind:-ship}"
  else
    printf '%s\n' unknown
  fi
}

# An absent backend in a legacy record means tmux.
window_backend() {
  local meta backend=''
  if fm_backend_meta_for_window "$1" "$STATE" meta; then
    fm_meta_get "$meta" backend backend
  fi
  printf '%s\n' "${backend:-tmux}"
}

window_harness() {
  local meta
  fm_backend_meta_for_window "$1" "$STATE" meta || return 0
  fm_meta_get "$meta" harness
}

window_label() {
  local w=$1 task
  task=$(window_to_task "$w" "$STATE")
  [ -n "$task" ] && printf 'fm-%s' "$task"
}

# The ONE derivation of a window's per-window marker key: `:`, `/` and `.` become
# `_` so a window name is usable as a filename suffix. Every per-window file the
# watcher keeps is named by it (.hash-, .count-, .stale-, .stale-since-,
# .wedge-escalations-, .wedge-permanent-, .wedge-terminal-queued-,
# .wedge-rollback-failed-, .paused-*, .writing-*, .validating-*,
# .waiting-*), and live homes
# hold those markers on disk under the current format, so the format lives here
# alone: a second copy is how a future change to it silently orphans a window's
# markers instead of clearing them. The helpers below take the derived key
# rather than re-deriving it, so one poll of one window derives it once.
window_key() {  # <window> [output-variable]
  local _wk_value=${1//:/_}
  _wk_value=${_wk_value//\//_}
  _wk_value=${_wk_value//./_}
  if [ -n "${2:-}" ]; then printf -v "$2" '%s' "$_wk_value"
  else printf '%s' "$_wk_value"; fi
}

inbox_steer_escalate() {  # <window> <task> <record> <reason>
  local w=$1 task=$2 rec=$3 reason
  reason="stale: $w (unread firstmate instruction: $rec $4)"
  if [ ! -d "${rec%/*}" ] || [ ! -f "$rec" ]; then
    fm_task_inbox_due_action "$STATE" "$task" >/dev/null || true
    return 0
  fi
  watch_event_append stale "inbox-ack:$task:${rec##*/}" "$reason" || exit 1
  if ! fm_task_inbox_record_escalated "$STATE" "$task" "$rec"; then
    echo "error: stale wake was queued for $task but its inbox escalation marker could not be written" >&2
    exit 1
  fi
  wake "$reason"
}

# Steering-inbox loss detection, one cheap check per recorded window per poll.
# bin/fm-task-inbox-lib.sh owns delivery, busy-deferral, retry, and escalation policy.
# Endpoint and busy checks precede delivery so recovery never types into a busy,
# dead, or missing worker; the ring helper protects pending composer text.
# Normal retries keep the watcher blocking rather than waking firstmate.
# Runs for secondmates too: their pane-staleness exemption is about quiet panes
# being healthy, while an unacknowledged instruction can still be a stuck steer.
inbox_steer_check() {  # <window> <task> [resumed]
  local w=$1 task=$2 action verb rec count tail40 reason='' ring_rc backend agent_state
  # The asynchronous pause owner can be handing an older notice to a new
  # endpoint. Let it record this attempt before another poll tries to ring.
  if [ "${3:-}" != resumed ] && [ -f "$STATE/.watch-pause-$task.lock/pid" ] &&
    pause_operation_running "$STATE/.watch-pause-$task.lock"; then return 0; fi
  action=$(fm_task_inbox_due_action "$STATE" "$task") || return 0
  verb=${action%% *}
  [ "$verb" != quiet ] || return 0
  [ "${3:-}" != resumed ] || [ "$verb" = ring ] || return 0
  if [ "$verb" = retry ] && [ -n "$(status_own_open_decisions "$STATE/$task.status")" ]; then
    return 0
  fi
  rec=${action#* }
  count=
  case "$verb" in
    escalate)
      count=${rec##* }
      rec=${rec% *}
      ;;
  esac
  backend=$(window_backend "$w")
  agent_state=$(fm_backend_agent_state "$backend" "$w" 2>/dev/null || true)
  [ "${3:-}" != resumed ] || [ "$agent_state" = alive ] || return 0
  case "$agent_state" in
    dead|missing)
      if [ "$verb" = retry ]; then
        fm_task_inbox_clear_retry "$STATE" "$task" "$rec" || true
      else
        inbox_steer_escalate "$w" "$task" "$rec" 'is unhandled and the agent has exited or its endpoint is missing. Recover the worker.'
      fi
      return 0
      ;;
  esac
  if [ "$(status_worker_wait_verb "$STATE/$task.status")" = needs-decision ]; then
    [ "${3:-}" != resumed ] || return 0
    if [ "$verb" != retry ] && fm_task_inbox_ack_overdue "$rec"; then
      inbox_steer_escalate "$w" "$task" "$rec" 'inbox acknowledgement overdue while the worker waits for a decision'
    fi
    return 0
  fi
  watcher_capture "$backend" "$w" 40 "$(window_label "$w")" || WATCHER_CAPTURE=
  tail40=$WATCHER_CAPTURE
  if window_is_busy "$w" "$tail40"; then
    [ "${3:-}" != resumed ] || return 0
    [ "$verb" != retry ] || return 0
    if fm_task_inbox_ack_overdue "$rec"; then
      inbox_steer_escalate "$w" "$task" "$rec" 'inbox acknowledgement overdue while the worker is busy'
      return 0
    fi
    if ! count=$(fm_task_inbox_record_busy "$STATE" "$task" "$rec"); then
      [ -f "$rec" ] || return 0
      reason="stale: $w (steering-inbox busy bookkeeping unwritable: ${rec%/*}/.busy-state cannot be written while $rec stays unhandled; inspect the inbox directory)"
    else
      return 0
    fi
    verb=escalate
  elif [ "${3:-}" = resumed ]; then
    # A live agent can still be reading its launch input. The ordinary
    # watcher ladder handles uncertain or occupied composers later.
    case "$WINDOW_BUSY_VERDICT" in 'idle fm-spawn') return 0 ;; 'idle '*) ;; *) return 0 ;; esac
    [ "$(fm_backend_composer_state "$backend" "$w" "fm-$task" 2>/dev/null)" = empty ] || return 0
    [ -f "$rec" ] && [ ! -L "$rec" ] || return 0
  elif [ "$verb" != retry ] && ! fm_task_inbox_clear_busy "$STATE" "$task"; then
    reason="stale: $w (steering-inbox busy bookkeeping unwritable: ${rec%/*}/.busy-state cannot be reset after a non-busy check; inspect the inbox directory)"
    verb=escalate
  fi
  case "$verb" in
    ring)
      ring_rc=0
      fm_task_inbox_ring "$backend" "$w" "$rec" "$(window_label "$w")" || ring_rc=$?
      if [ "$ring_rc" -eq 3 ]; then
        inbox_steer_escalate "$w" "$task" "$rec" 'is unhandled and the agent has exited or its endpoint is missing. Recover the worker.'
        return 0
      fi
      if ! fm_task_inbox_record_ring "$STATE" "$task" "$rec"; then
        if [ ! -f "$rec" ]; then
          fm_task_inbox_due_action "$STATE" "$task" >/dev/null || true
          return 0
        fi
        if [ -d "${rec%/*}" ]; then
          reason="stale: $w (steering-inbox ladder bookkeeping unwritable: ${rec%/*}/.ring-state cannot be written while $rec stays unhandled; the doorbell cannot advance toward escalation - inspect the inbox directory)"
          watch_event_append stale "$w" "$reason" || exit 1
          wake "$reason"
        fi
      fi
      triage_log "steer-inbox delivery attempt: $task ${rec##*/} result=$ring_rc"
      ;;
    retry)
      ring_rc=0
      fm_task_inbox_ring "$backend" "$w" "$rec" "$(window_label "$w")" || ring_rc=$?
      if ! fm_task_inbox_clear_retry "$STATE" "$task" "$rec" && [ -f "$rec" ]; then
        reason="stale: $w (steering-inbox retry mark unremovable: ${rec%/*}/.retry-ring cannot be removed, so $rec would ring on every poll - inspect the inbox directory)"
        watch_event_append stale "$w" "$reason" || exit 1
        wake "$reason"
      fi
      triage_log "steer-inbox retry ring: $task ${rec##*/} result=$ring_rc"
      ;;
    escalate)
      inbox_steer_escalate "$w" "$task" "$rec" \
        "${reason:-still unhandled after $count doorbell delivery attempts. Inspect the worker.}"
      ;;
  esac
}

# Reuse the current backlog holds for as long as its file-backed inputs match.
# A backlog read failure is unknown, not evidence that an old worker deadline is actionable.
# The same scan names the open captain calls (CAPTAIN_HOLD_IDS) and the parked
# rows (PARKED_HOLD_IDS): unfinished rows whose hold is the captain's or parked.
# A blocked backlog row waits for its dependency just as a held row waits
# for its hold to clear.
pause_backlog_hold() {  # <task>: 0 held or blocked, 1 neither, 2 unavailable
  local rows ids data=${FM_DATA_OVERRIDE:-$FM_HOME/data} store="$STATE/.watch-backlog-holds" signature prior=''
  if [ -z "${PAUSE_HOLD_SCAN:-}" ]; then
    PAUSE_HOLD_SCAN=unavailable
    [ "$WATCH_BACKLOG_PROBED" = 1 ] || watcher_backlog_probe
    signature=${WATCH_BACKLOG_SIG:+holds-and-blocked:$WATCH_BACKLOG_SIG}
    if [ -n "$signature" ] && [ -f "$store" ] && [ ! -L "$store" ] &&
      { IFS= read -r prior && [ "$prior" = "$signature" ] &&
        IFS= read -r PAUSE_HOLD_IDS && IFS= read -r CAPTAIN_HOLD_IDS && IFS= read -r PARKED_HOLD_IDS; } < "$store"; then
      PAUSE_HOLD_SCAN=ready
    else
      rows=$(FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$data" \
        bash "$SCRIPT_DIR/fm-tasks-axi.sh" list --state held --fields hold_kind --limit 1000000 2>/dev/null) || return 2
      ids=$(printf '%s\n' "$rows" | python3 -c '
import csv, re, sys
held, captain, parked = [], [], []
columns = ["id", "state", "kind", "repo", "title", "hold_kind"]
for line in sys.stdin:
    header = re.match(r"tasks\[\d+\]\{([^}]*)\}:", line)
    if header:
        columns = header.group(1).split(",")
        continue
    if not line.startswith("  "): continue
    row = dict(zip(columns, next(csv.reader([line.strip()], escapechar="\\"), [])))
    if re.fullmatch(r"[A-Za-z0-9._-]+", row.get("id", "")) and len(row) >= 5:
        held.append(row["id"])
        if row.get("state") != "done" and row.get("hold_kind") in ("captain", "parked"):
            (captain if row["hold_kind"] == "captain" else parked).append(row["id"])
# Without hold kinds the scan cannot prove a row free of either hold.
kinds = "hold_kind" in columns
print(" ".join(held))
print(" ".join(captain) if kinds else "?")
print(" ".join(parked) if kinds else "?")
') || return 2
      # Command substitution removes trailing newlines, including empty lists.
      # Restore the three rows before writing or distinguishing empty fields.
      { IFS= read -r PAUSE_HOLD_IDS; IFS= read -r CAPTAIN_HOLD_IDS || :; IFS= read -r PARKED_HOLD_IDS || :; } <<< "$ids"
      if rows=$(FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$data" \
        bash "$SCRIPT_DIR/fm-tasks-axi.sh" list --blocked --limit 1000000 2>/dev/null); then
        PAUSE_HOLD_IDS+=$(printf '%s\n' "$rows" | awk -F, '/^  [A-Za-z0-9._-]+,/ { sub(/^  /, ""); printf " %s", $1 }')
      else
        # Keep the holds we observed and retry the unavailable view next poll.
        signature=''
      fi
      if [ -n "$signature" ]; then
        watcher_write_memo "$store" "$signature"$'\n'"$PAUSE_HOLD_IDS"$'\n'"$CAPTAIN_HOLD_IDS"$'\n'"$PARKED_HOLD_IDS"
      fi
      PAUSE_HOLD_SCAN=ready
    fi
  fi
  [ "$PAUSE_HOLD_SCAN" = ready ] || return 2
  case " $PAUSE_HOLD_IDS " in *" $1 "*) return 0 ;; esac
  return 1
}

# A backlog hold gates dispatch, so it keeps a parked worker parked and a
# held row unlaunched. A live worker still hears that its own declared wait
# ended unless the captain holds its row: on 10 Dec a follow-up hold left a
# live worker idle in its pane for an hour after its job finished.
pause_hold_silences() {  # <task>: 0 silence the notice, 1 deliver, 2 unavailable
  local rc=0
  pause_backlog_hold "$1" || rc=$?
  [ "$rc" = 0 ] || return "$rc"
  fm_task_parking_confirmed "$STATE/$1.parked" && return 0
  [ "$CAPTAIN_HOLD_IDS" != '?' ] || return 0
  case " $CAPTAIN_HOLD_IDS " in *" $1 "*) return 0 ;; esac
  return 1
}

resume_wait_observe() {
  local task=$1 key=$2 cause=$3 parked_gen
  fm_meta_get "$STATE/$task.parked" spawn_gen parked_gen
  owned_wait observe resume "$task" "$parked_gen:$key" "$cause" "${@:4}"
}

clear_resume_wait() {
  [ ! -e "$STATE/owned-waits/resume/$1" ] || owned_wait clear resume "$1"
}

pause_operation_running() {  # <lock>
  local operation_owner=''
  fm_lock_read_value operation_owner "$1/pid"
  [ -n "$operation_owner" ] && ! fm_lock_owner_gone "$1" "$operation_owner"
}

pause_write_wake() {  # <task> <fault|reminder> <reason>
  local tmp
  tmp=$(mktemp "$STATE/.watch-pause-wake.XXXXXX") || return 1
  if ! { printf '%s\n%s\n' "$2" "$3" > "$tmp" && mv -f -- "$tmp" "$STATE/.watch-pause-wake-$1"; }; then
    rm -f -- "$tmp"
    return 1
  fi
}

# The child owns the attempt and its receipts, even across watcher turnover.
# The watcher publishes a fault from its receipt through the normal wake gate.
# Both pause paths share a task lock; fm-control still owns the lifecycle lock.
pause_operation_start() {  # <task> <series-lock-or-empty> <function> [<args>...]
  local task=$1 series=$2 operation=$3 lock="$STATE/.watch-pause-$1.lock"
  shift 3
  # A desktop can have many expired waits after a long pause. Keep their
  # clocks and messages, but choose just one parked controller before forking.
  # Scans visit tasks in order, so wrap to the first one after the last turn.
  if [ "${wait_paced:-0}" = 1 ] && [ "$operation" = pause_timed_delivery ] &&
    [ -z "$series" ] && [ -f "$STATE/$task.parked" ]; then
    if [ -z "${wait_selected[0]:-}" ] ||
      { [[ "$task" > "$wait_cursor" ]] && [[ ! "${wait_selected[0]}" > "$wait_cursor" ]]; }; then
      wait_selected=("$task" "$@")
    fi
    return 0
  fi
  (
    local obligation_batch_reason=''
    trap '' HUP
    [ -z "$series" ] || fm_lock_try_acquire "$series" || exit 0
    trap 'fm_lock_release "$lock"; [ -z "$series" ] || fm_lock_release "$series"' EXIT
    fm_lock_try_acquire "$lock" || exit 0
    if [ "$operation" = pause_timed_delivery ] && [ "$series" = "$STATE/.watch-general-resume.lock" ]; then
      # The child owns both locks. A competing sweep cannot advance the cursor.
      watcher_write_memo "$STATE/.watch-timed-resume.cursor" "$task" || exit 1
    fi
    "$operation" "$task" "$@" || triage_log "pause operation could not record its outcome: $task ($operation)"
    if [ -n "$obligation_batch_reason" ] && [ ! -f "$STATE/.watch-pause-wake-$task" ]; then
      pause_write_wake "$task" reminder "$obligation_batch_reason"
    fi
  ) </dev/null >>"$TRIAGE_LOG" 2>&1 &
}

collect_pause_wakes() {
  local result kind reason task key rc
  for result in "$STATE"/.watch-pause-wake-*; do
    [ -f "$result" ] || continue
    task=${result##*/.watch-pause-wake-}
    pause_operation_running "$STATE/.watch-pause-$task.lock" && continue
    { IFS= read -r kind && reason=$(cat); } < "$result" || continue
    if [ "$kind" = fault ]; then
      key="ready-work:primary:pause:$task"
      fm_lock_try_acquire "$FM_WAKE_QUEUE_LOCK" || continue
      rc=0
      if ! fm_wake_queued_carries_locked check "$key" &&
        watch_queued_event_actionable check "$key" "$reason"; then
        fm_wake_append_locked check "$key" "$reason" try || rc=$?
      fi
      fm_lock_release "$FM_WAKE_QUEUE_LOCK"
      [ "$rc" -ne 75 ] || continue
      [ "$rc" -eq 0 ] || return "$rc"
    fi
    # After publication, the queue owns recovery if the watcher exits here.
    rm -f -- "$result" || return 1
    wake "$reason"
  done
}

# A declared condition gets the same resume steer a human would send, once
# per declaration. Run before pane triage, including for changing panes:
# resumption must not depend on a stale hash or a supervisor handling a wake.
# An active turn can still receive the durable response through the inbox.
# fm-send owns durable delivery; a parked worker with a queued notice needs
# lifecycle recovery before the ordinary inbox retry can ring its pane.
# Every control action resolves a task by its record, so a parked record whose
# task record is gone can never be resumed, and its declared wait retried that
# resume forever. Past a settling delay, a closed or absent task retires the
# record into its data folder; an open task pages the primary once.
parked_orphan_tick() {  # <task>
  local task=$1 rc=0 data=${FM_DATA_OVERRIDE:-$FM_HOME/data} name age period=${FM_PARKED_ORPHAN_SECS:-600}
  age=$(age_of "$STATE/$task.parked")
  if [ "$age" -lt "$period" ]; then
    # The scan started before age was measured, so this can only retry early.
    if [ -n "${wait_scan_now:-}" ] && [[ "$period" =~ ^[0-9]{1,9}$ ]]; then
      wait_recheck_at=$((wait_scan_now + 10#$period - age))
    fi
    return 0
  fi
  fm_watch_backlog_wait_state "$task" || rc=$?
  case "$rc" in
    0|3)
      mkdir -p "$data/$task" || return 1
      name="parked-orphan.$(fm_platform_epoch)"
      mv -f -- "$STATE/$task.parked" "$data/$task/$name" || return 1
      rm -f -- "$STATE/.pause-notice-$task" "$STATE/.pause-retries-$task" "$STATE/.pause-legacy-checked-$task" \
        "$STATE/.pause-resume-failed-$task" "$STATE/.parked-orphan-$task"
      fm_obligation_clear "pause-$task" || return 1
      triage_log "retired the parked record of $task, which has no task record (backlog: $([ "$rc" = 0 ] && echo closed || echo absent)); kept as data/$task/$name" ;;
    1)
      [ ! -e "$STATE/.parked-orphan-$task" ] || return 0
      : > "$STATE/.parked-orphan-$task" || return 1
      fm_wake_append check "firstmate-fault:parked-orphan-$task" \
        "check: FIRSTMATE FAULT: open task $task is parked without its task record (state/$task.meta), so no resume can reach it. Relaunch it from its brief or close it" ;;
  esac
}

# Suite progress is independent of declared waits and terminal backend state.
test_run_stall_tick() {
  local poll=${FM_TEST_STALL_POLL_SECS:-30} limit=${FM_TEST_STALL_SECS:-600}
  local dir=${FM_TEST_LOCK_DIR:-/tmp} task runner suite mark key condition reason rows
  [[ $poll =~ ^[1-9][0-9]{0,8}$ ]] || poll=30
  [[ $limit =~ ^[1-9][0-9]{0,8}$ ]] || limit=600
  [ "$SECONDS" -ge "${TEST_STALL_NEXT_POLL:-0}" ] || return 0
  TEST_STALL_NEXT_POLL=$((SECONDS + poll))
  compgen -G "$dir/firstmate-testrun-*.root" >/dev/null || return 0
  rows=$(python3 -B "$SCRIPT_DIR/fm_test_progress.py" "$STATE" "$dir" "$limit") || return 1
  [ -n "$rows" ] || return 0
  while IFS=$'\t' read -r key mark task runner suite condition; do
    reason="check: $task: test runner PID $runner ($suite): $condition. Review the task job receipt and runner log."
    fm_lock_try_acquire "$FM_WAKE_QUEUE_LOCK" || continue
    if [ -d "${mark%/*}" ] && [ ! -e "$mark" ]; then
      if fm_wake_queued_keys_locked check | grep -Fxq -- "$key" \
        || fm_wake_append_locked check "$key" "$reason" try; then
        : > "$mark" || true
      fi
    fi
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  done <<< "$rows"
}

paused_until_resume() {  # <window> <task> <declared-wait-line>
  local win=$1 task=$2 last=$3 until='' threshold='' load ceiling marker key hold_rc wait_rc=1 legacy stamp age message check_rc due=0 timed=0 migration=0 unsafe=0
  local old_marker notice parked=0 retry=0 reason wait_task='' wait_problem='' target
  local answer remote_wait=0 park_cause win_key action_key='' action_rc=0 parked_gen general_paused=0
  local load_cleared=0 job_declared=0 reminders='' dependency_failed='' legacy_due='' wait_review=''
  [ -n "$task" ] || return 0
  pause_operation_running "$STATE/.watch-pause-$task.lock" && return 0
  fm_general_pause_applies "$STATE" "$task" && general_paused=1
  if [ "$general_paused" = 1 ] && ! fm_task_parking_confirmed "$STATE/$task.parked"; then
    [ -z "${wait_scan_now:-}" ] || wait_recheck_at=0
    return 0
  fi
  fm_meta_get "$STATE/$task.parked" park_cause park_cause
  case "$park_cause" in
    general-pause|codex-weekly-quota)
      [ -z "${wait_scan_now:-}" ] || wait_recheck_at=0
      return 0 ;;
  esac
  marker="$STATE/.pause-notice-$task"
  # Values are read in place: this runs for every paused task on every pass,
  # and each command substitution forks the whole watcher.
  window_key "$win" win_key
  old_marker="$STATE/.paused-resumed-$win_key"
  if ! status_is_paused "$last"; then
    rm -f "$marker" "$old_marker" "$STATE/.pause-legacy-checked-$task"
    clear_resume_wait "$task" || return 1
    fm_obligation_clear "pause-$task" || return 1
    fm_obligation_clear "wait-$task" || return 1
    [ -z "${wait_scan_now:-}" ] || wait_recheck_at=0
    return 0
  fi
  if fm_task_notice_paused "$task"; then
    [ -z "${wait_scan_now:-}" ] || wait_recheck_at=0
    return 0
  fi
  if status_wait_action_key "$last" action_key; then
    pause_primary_action_ready "$task" "$last" "$action_key" || action_rc=$?
    if [ "$action_rc" != 0 ]; then
      # A parked worker can name a closed action or a key that nobody
      # registered. Both lack a current owner to deliver the next result.
      if [ "$action_rc" = 2 ] && [ -z "$park_cause" ] && fm_task_parking_confirmed "$STATE/$task.parked"; then
        fm_meta_get "$STATE/$task.parked" spawn_gen parked_gen
        worker_parked_step_review "$task" "$parked_gen" "$last" "$action_key" || return 1
        # A writer can leave without creating an action file. Its lock
        # is outside the action directory used for scan invalidation.
        [ -z "${wait_scan_now:-}" ] || wait_recheck_at=$((wait_scan_now + 60))
        return 0
      fi
      [ -z "${wait_scan_now:-}" ] || wait_recheck_at=0
      return 0
    fi
    wait_rc=0
  elif status_wait_task_id "$last" wait_task; then
    target=$(fm_dependency_cycle "$task" "$wait_task") || target=
    wait_rc=0
    fm_dependency_state "$wait_task" || wait_rc=$?
    case "$wait_rc" in
      0|1) ;;
      3)
        if [ -f "$STATE/$wait_task.meta" ]; then
          # A known failure is a result for the waiter to act on. Keep the
          # declared wait until the waiter resolves or replaces it.
          wait_rc=1
          dependency_failed=failed
        elif fm_dependency_has_remote_routes; then
          wait_rc=1
          remote_wait=1
        else
          wait_problem="Dependency $wait_task has no open task or completion."
        fi ;;
      *) wait_problem="The state of dependency $wait_task could not be verified." ;;
    esac
    if [ -n "$target" ]; then
      wait_problem="Task waits form a cycle through $target."
    fi
    if [ "$wait_rc" -le 1 ]; then
      hold_rc=0; pause_backlog_hold "$task" || hold_rc=$?
      if [ "$hold_rc" = 1 ]; then
        if [[ "$wait_task" = *:* ]] || [ "$remote_wait" = 1 ]; then
          dependency_remote_waits+=("$task" "$wait_task" "$last")
        elif [ "$wait_rc" = 0 ]; then
          # Deliver unread results before the notice that clears this wait.
          # That notice itself can carry the final local publication.
          status_last_phase_line "$STATE/$wait_task.status" answer
          fm_dependency_local_result "$task" "$wait_task" "$last" satisfied "$answer" ||
            { triage_log "dependency delivery deferred: $task"; return 0; }
        else
          fm_dependency_local_result "$task" "$wait_task" "$last" "$dependency_failed" ||
            triage_log "dependency delivery deferred: $task"
        fi
      fi
    fi
  elif status_is_own_job_wait "$last"; then
    wait_rc=0
    job_declared=1
    python3 "$SCRIPT_DIR/fm-pause-job.py" "$STATE" "$task" "$last" || wait_rc=$?
    if [ "$wait_rc" = 4 ]; then
      fm_obligation_observe "wait-$task" worker-wait "$last" \
        "the durable jobs that parked $task could not be verified" "$STATE/$task.parked" "$task"
      return
    fi
    # The job is already an observed condition. There is no missing deadline
    # for the primary to supply while the record still reports live work.
    if [ "$wait_rc" = 1 ]; then
      fm_obligation_clear "pause-$task" && fm_obligation_clear "wait-$task"
      return
    fi
  else
    # A legacy free-text pause gets one recheck without guessing its process.
    wait_rc=2
    case "$last" in
      *'[wait-job='*|*'[wait-pid='*) wait_rc=0; job_declared=1 ;;
      *) [ ! -d "$STATE/$task.jobs" ] || wait_rc=0 ;;
    esac
    if [ "$wait_rc" = 0 ]; then
      # Verify positive job waits together, once per pass. Always recheck
      # missing or changed declarations before allowing a worker to resume.
      if [ -n "${wait_scan_now:-}" ] && [[ "$last" = *'[wait-job='* ]] &&
        [ -z "${verified_job_waits:-}" ]; then
        verified_job_waits=$(python3 "$SCRIPT_DIR/fm-pause-job.py" --running "$STATE") || verified_job_waits=''
        verified_job_waits=$'\n'"$verified_job_waits"$'\n'
      fi
      if [[ "${verified_job_waits:-}" = *$'\n'"$task"$'\t'"$last"$'\n'* ]]; then
        wait_rc=3
      else
        python3 "$SCRIPT_DIR/fm-pause-job.py" "$STATE" "$task" "$last" || wait_rc=$?
      fi
      if [ "$wait_rc" = 3 ]; then
        wait_rc=1
        reminders=once
        wait_review="the declared jobs for $task are still running"
      fi
    fi
  fi
  legacy="$STATE/.pause-legacy-checked-$task"
  if [ -z "$action_key" ] && status_paused_load1 "$last" threshold; then
    check_rc=0
    ceiling=$(FM_HOME="$FM_HOME" FM_CONFIG_OVERRIDE="$CONFIG" bash "$SCRIPT_DIR/fm-capacity.sh" --check-load-wait "$threshold") || check_rc=$?
    case "$check_rc" in 0) unsafe=1 ;; 1) ;; *) unsafe=2 ;; esac
    # uptime prints both Linux's "load average" and Darwin's "load averages".
    load=$(LC_ALL=C uptime 2>/dev/null | sed -nE 's/.*load averages?:[[:space:]]*([0-9]+([.][0-9]+)?).*/\1/p')
    case "$load" in
      ''|*[!0-9.]*) ;;
      *) if awk -v l="$load" -v t="$threshold" 'BEGIN {exit !(l < t)}'; then due=1; load_cleared=1; fi ;;
    esac
    timed=1
  fi
  if [ -z "$action_key" ] && status_paused_until "$last" until; then
    [ "$(fm_platform_epoch)" -lt "$until" ] || due=1
    timed=1
  fi
  # Discard a legacy recheck marker that could suppress this condition's notice.
  if { [ "$timed" = 1 ] || [ -n "$wait_task" ]; } && [ -e "$legacy" ]; then
    rm -f "$marker" "$old_marker" "$legacy"
  fi
  [ "$wait_rc" != 0 ] || due=1
  [ "$unsafe" = 0 ] || due=1
  [ -z "$wait_problem" ] || due=1
  # A date can trigger a recheck, never certify a durable job that is
  # queued, starting or running.
  if [ "$job_declared" = 1 ] && [[ "$last" = *'[wait-job='* ]] && [ "$wait_rc" = 1 ]; then
    due=0
  fi
  if [ "$due" = 1 ] && fm_task_parking_confirmed "$STATE/$task.parked"; then
    if [ -n "$wait_problem" ] || [ "$unsafe" != 0 ]; then
      FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-primary-action.sh" open "$task" \
        clarify-parked-wait "Verify the parked worker's prerequisite before resume. ${wait_problem:-The load threshold could not be met or verified.}" ||
        return 1
      due=0
    elif { [ -n "$wait_task" ] || [ "$job_declared" = 1 ]; } && [ "$wait_rc" != 0 ]; then
      # A date is a recheck point when a separate prerequisite was named.
      # It cannot by itself authorize starting a parked worker.
      due=0
    elif [ -n "$threshold" ] && [ "$load_cleared" = 0 ]; then
      due=0
    fi
  fi
  # A condition can be valid and still take indefinitely. Review its age
  # independently of the worker's condition-triggered resume. An explicit
  # time delegates that first review to the existing timed-resume path.
  if [ -z "$until" ] && [ "$due" = 0 ] &&
    { [ -n "$wait_task" ] || [ "$wait_rc" != 2 ] || [ "$timed" = 1 ] || [ -e "$legacy" ]; }; then
    # Keep the first notice for proven local prerequisites. The poll still
    # checks them for completion or loss of verification.
    if [ "$wait_rc" = 1 ] && [ "$remote_wait" = 0 ] && [ -z "$wait_problem" ]; then
      case "$wait_task" in ''|*:*) ;; *) reminders=once ;; esac
    fi
    _fm_status_at_epoch "$last" stamp || :
    fm_obligation_observe "wait-$task" worker-wait "$last" \
      "${wait_review:-primary must review the unresolved wait for $task and obtain a dated recheck or resolve its prerequisite}: $last" \
      "$STATE/$task.status" "$task" "$stamp" "" "$reminders" || return 1
  else
    fm_obligation_clear "wait-$task" || return 1
  fi
  if [ "$due" = 0 ] && [ "$timed" = 0 ] && [ "$wait_rc" = 2 ] && [ ! -e "$legacy" ]; then
    stamp=$(printf '%s' "$last" | sed -n 's/.*\[at=\([0-9][0-9]*\)\].*/\1/p')
    if [ -n "$stamp" ]; then age=$(( $(fm_platform_epoch) - stamp )); else age=$(age_of "$STATE/$task.status"); fi
    if [ "$age" -ge 60 ]; then
      if fm_task_parking_confirmed "$STATE/$task.parked"; then
        FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-primary-action.sh" open "$task" \
          clarify-parked-wait 'Identify the observable condition for this parked worker and resume only when it is met.' || return 1
        : > "$legacy"
        return 0
      fi
      due=1; migration=1
    elif [ -n "${wait_scan_now:-}" ]; then
      legacy_due=$((wait_scan_now + 60 - age))
    fi
  fi
  if [ "$due" = 0 ]; then
    clear_resume_wait "$task" || return 1
    fm_obligation_clear "pause-$task" || return 1
    if [ -n "${wait_scan_now:-}" ] && [ -n "$until" ] &&
      [ "$wait_rc" = 2 ] && [ -z "$threshold" ] && [ "$until" -gt "$wait_scan_now" ]; then
      wait_recheck_at=$until
    elif [ -n "$legacy_due" ]; then
      wait_recheck_at=$legacy_due
    fi
    return 0
  fi
  hold_rc=0; pause_hold_silences "$task" || hold_rc=$?
  if [ "$hold_rc" = 0 ]; then
    clear_resume_wait "$task" || return 1
    fm_obligation_clear "pause-$task"
    return
  fi
  # Deliver through the durable inbox even during a busy turn: a background
  # wait can keep that turn busy after its declared deadline has passed.
  # The notice belongs to the declaration and task, including after resume
  # replaces its endpoint. Adopt pre-upgrade notices with their original age.
  key=$(printf '%s' "$last" | sed -n 's/^[^ ]* *\[[^]]*at=\([0-9]*\)[^]]*\].*/\1/p')
  [ -n "$key" ] || key=$last
  [ -z "$wait_task" ] || key="$key:$wait_task"
  if [ ! -e "$marker" ] && [ -f "$old_marker" ]; then
    mv "$old_marker" "$marker" || return 1
  fi
  notice=$(cat "$marker" 2>/dev/null || true)
  reason="declared wait for $task expired; check whether it can resume"
  if [ -f "$STATE/$task.parked" ]; then
    parked=1
    retry=$(fm_task_inbox_grace_secs)
    fm_obligation_clear "pause-$task" || return 1
    if [ "$general_paused" = 1 ]; then
      clear_resume_wait "$task"
      return
    fi
    if [ "$hold_rc" = 2 ]; then
      resume_wait_observe "$task" "$key" 'backlog hold verdict unavailable'
      return
    fi
    if [ ! -f "$STATE/owned-waits/resume/$task" ]; then
      if [ -n "$until" ] && [ "$wait_rc" = 2 ] && [ -z "$threshold" ]; then
        resume_wait_observe "$task" "$key" '' "$until" || return 1
      else
        resume_wait_observe "$task" "$key" '' || return 1
      fi
    fi
  elif [ "$hold_rc" = 2 ]; then
    return 0
  fi
  if [ "$notice" = "$key" ]; then
    if [ "$parked" = 1 ]; then
      if [ "$(age_of "$marker")" -ge "$retry" ]; then
        pause_operation_start "$task" '' pause_timed_delivery "$win" "$last" "$key" "$notice" "$reason" "$migration" ''
      fi
      return 0
    fi
    fm_obligation_observe "pause-$task" expired-wait "$key" "$reason" "$marker" "$task"
    return
  fi
  if [ "$parked" = 1 ] && [ "$notice" = "pending:$key" ] && [ "$(age_of "$marker")" -lt "$retry" ]; then
    return 0
  fi
  message="Your declared pause condition has been reached. Recheck the waiting condition and resume the task if it has cleared; append resolved with the pause's key when resuming, or declare the remaining wait. Pause: $last"
  if status_is_own_job_wait "$last"; then
    message="No jobs are still holding this wait. Inspect the terminal records before continuing. Only exit code 0 proves success. Previous wait: $last"
  fi
  if [ -n "$wait_task" ] && [[ "$wait_task" != *:* ]]; then
    status_last_phase_line "$STATE/$wait_task.status" answer
    # Landing can happen after the observer already delivered the result.
    # Still release the wait, without publishing the same result again.
    if [ -n "$answer" ] && ! fm_task_inbox_find_message "$STATE" "$task" '' '' "$wait_task" "$answer" >/dev/null; then
      message="$message
Task $wait_task: $answer"; fi
  fi
  if [ "$unsafe" = 1 ]; then
    message="Your load pause threshold $threshold is below the admission ceiling $ceiling and may never clear under current admission. Choose another exit condition and redeclare the wait. Pause: $last"
  elif [ "$unsafe" = 2 ]; then
    message="Your load pause cannot be compared with the current admission configuration. Repair the configuration or choose another exit condition. Pause: $last"
  elif [ "$migration" = 1 ]; then
    message="Your older pause has no verifiable reference. Recheck the condition and resume if it cleared. Redeclare with [wait-task=ID] for another task in this home, [wait-job=NAME] for a durable job, or [wait-pid=PID] for a background process. Pause: $last"
  elif [ -n "$wait_problem" ]; then
    message="$wait_problem Verify the reference and declare a live exit or resume the task. $message"
  fi
  pause_operation_start "$task" '' pause_timed_delivery "$win" "$last" "$key" "$notice" "$reason" "$migration" "$message"
}

# 0 resolved for this wait, 1 pending or unknown, 2 no current action or matching receipt.
pause_primary_action_ready() { # <task> <declaration> <action-key>
  local dir="$STATE/primary-actions/$1" stamp action_epoch action_state
  [ ! -e "$dir/$3" ] && [ ! -L "$dir/$3" ] || return 1
  if [ ! -e "$dir/.settled-$3" ] && [ ! -L "$dir/.settled-$3" ]; then
    [ ! -L "$dir" ] && { [ ! -e "$dir" ] || [ -x "$dir" ]; } || return 1
    return 2
  fi
  [ -f "$dir/.settled-$3" ] &&
    IFS=$'\t' read -r action_epoch action_state _ < "$dir/.settled-$3" &&
    [ "$action_state" = resolved ] || return 1
  _fm_status_at_epoch "$2" stamp || :
  [[ "$action_epoch" =~ ^[0-9]{1,12}$ ]] || return 1
  [ "$action_epoch" -ge "${stamp:-0}" ] || return 2
}

# The initial sender rings after resume. If capacity deferred that launch,
# its retry runs through the control plane alone. Recheck the newly published
# target under the metadata lock and use the existing delivery ladder once.
pause_deliver_after_retry() (
  local task=$1 meta="$STATE/$1.meta" lock target hold_rc=0
  [ -d "$STATE/$task.inbox" ] && [ ! -L "$STATE/$task.inbox" ] || exit 0
  # The other home controls may have changed during a long launch.
  PAUSE_HOLD_SCAN='' WATCH_BACKLOG_PROBED=0 pause_hold_silences "$task" || hold_rc=$?
  [ "$hold_rc" = 1 ] || exit 0
  lock=$(fm_meta_lock_path "$meta") || exit 0
  fm_lock_try_acquire "$lock" || exit 0
  trap 'fm_lock_release "$lock"' EXIT
  [ ! -e "$STATE/$task.parked" ] && [ ! -L "$STATE/$task.parked" ] &&
    ! task_lifecycle_busy "$task" && ! fm_general_pause_applies "$STATE" "$task" &&
    [ "$(status_declared_wait_line "$STATE/$task.status")" = "$2" ] &&
    [ "$(cat "$STATE/.pause-notice-$task" 2>/dev/null)" = "$3" ] || exit 0
  fm_backend_validate_task_endpoint "$meta" "$task" >/dev/null 2>&1 || exit 0
  target=$FM_BACKEND_VALIDATED_TARGET
  [ "$(window_to_task "$target" "$STATE")" = "$task" ] || exit 0
  inbox_steer_check "$target" "$task" resumed
)

pause_timed_delivery() {
  local task=$1 win=$2 last=$3 key=$4 notice=$5 reason=$6 migration=$7 message=$8
  local marker="$STATE/.pause-notice-$task" legacy="$STATE/.pause-legacy-checked-$task"
  local before after parked=0 retry_output retry_rc park_cause action_key retry_note='' current
  # A replacement watcher or a new declaration can overtake the dispatch.
  fm_meta_get "$STATE/$task.parked" park_cause park_cause
  case "$park_cause" in general-pause|codex-weekly-quota) return 0 ;; esac
  status_parked_wait_line "$STATE/$task.status" current
  [ -f "$STATE/$task.meta" ] && ! task_lifecycle_busy "$task" &&
    ! fm_general_pause_applies "$STATE" "$task" &&
    [ "$current" = "$last" ] &&
    [ "$(cat "$marker" 2>/dev/null || true)" = "$notice" ] || return 0
  if status_is_own_job_wait "$last"; then
    fm_task_parking_confirmed "$STATE/$task.parked" &&
      python3 "$SCRIPT_DIR/fm-pause-job.py" "$STATE" "$task" "$last" || return 0
  elif [[ "$last" = *'[wait-job='* ]]; then
    # Re-read the exact declaration at handoff. A timer, a parked
    # registration and a job without a PID are not completion evidence.
    local result
    result=$(python3 "$SCRIPT_DIR/fm-pause-job.py" --result "$STATE" "$task" "$last") || return 0
    case "$result" in
      'Job '*' passed (exit 0).'|'Job '*' failed '*|'Job '*' was stopped.'*)
        message="Your declared pause condition has been reached. $result Recheck the waiting condition and resume the task if clear. Pause: $last" ;;
      *) message="Your durable job needs review. $result Verify the result before continuing. Pause: $last" ;;
    esac
  fi
  if action_key=$(status_wait_action_key "$last"); then
    pause_primary_action_ready "$task" "$last" "$action_key" || return 0
  fi
  [ ! -f "$STATE/$task.parked" ] || parked=1
  if [ "$notice" = "$key" ]; then
    [ "$parked" = 1 ] && [ "$(age_of "$marker")" -ge "$(fm_task_inbox_grace_secs)" ] || return 0
    if pause_alignment_refused "$task"; then
      resume_wait_observe "$task" "$key" 'resume refused by control-plane alignment'
      return
    fi
    if retry_output=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
      "$SCRIPT_DIR/fm-control.sh" "$task" resume 2>&1); then
      clear_resume_wait "$task" || return 1
      fm_obligation_clear "pause-$task" || return 1
      triage_log "timed-pause resume retry succeeded: $task ($win)"
      pause_deliver_after_retry "$task" "$last" "$key" || triage_log "resume inbox check deferred: $task"
      return 0
    else
      retry_rc=$?
    fi
    retry_output=${retry_output:-resume exited with status $retry_rc without a diagnostic}
    pause_alignment_record "$task" "$retry_output"
    resume_wait_observe "$task" "$key" "$retry_output" --exit-status "$retry_rc" || return 1
    touch "$marker" || return 1
    triage_log "timed-pause resume deferred: $task ($win); watcher owns resume retries after $(fm_task_inbox_grace_secs)s; $retry_output"
    return 0
  fi
  before=$(find "$STATE/$task.inbox" -maxdepth 2 -name '*.msg' 2>/dev/null | wc -l)
  printf '%s' "$key" > "$marker" || return 1
  [ "$migration" != 1 ] || : > "$legacy"
  if retry_output=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_SEND_NO_GUARD=1 "$SCRIPT_DIR/fm-send.sh" "$task" "$message" 2>&1); then
    clear_resume_wait "$task" || return 1
    triage_log "sent timed-pause resume: $win"
  else
    retry_rc=$?
    [ -n "$retry_output" ] || retry_output="send exited with status $retry_rc without a diagnostic"
    printf '%s\n' "$retry_output" >&2
    after=$(find "$STATE/$task.inbox" -maxdepth 2 -name '*.msg' 2>/dev/null | wc -l)
    if [ "$parked" = 1 ]; then
      if [ "$after" -gt "$before" ]; then
        touch "$marker" || return 1
      else
        printf 'pending:%s' "$key" > "$marker" || return 1
      fi
      resume_wait_observe "$task" "$key" "$retry_output" --exit-status "$retry_rc" || return 1
      retry_note="; watcher owns resume retries after $(fm_task_inbox_grace_secs)s"
    elif [ "$after" -le "$before" ]; then
      reason="check: unverifiable wait for $task: $message The worker could not be reached; reconcile its wait."
      if ! pause_write_wake "$task" fault "$reason"; then
        rm -f -- "$marker" "$legacy"
        return 1
      fi
    fi
    # A send that left the message in the inbox delivers it later.
    if [ "$after" -gt "$before" ]; then
      triage_log "timed-pause resume queued for later delivery: $win$retry_note"
    else
      triage_log "timed-pause resume failed: $win$retry_note"
    fi
  fi
  [ "$parked" = 1 ] || [ ! -f "$marker" ] || fm_obligation_observe "pause-$task" expired-wait "$key" "$reason" "$marker" "$task"
}

# 0 (benign/absorb) if EVERY task in a no-verb "signal:" wake has positive work
# evidence; 1 otherwise. Each task may satisfy the authoritative working proof,
# or an eligible bare turn-end may use the opt-in pane-churn proof below.
#
# OFF unless the home creates config/turnend-churn-absorb. The first two proofs
# read a verdict the harness itself vouches for; this one infers execution from
# rendered bytes, which is weaker, so widening the absorb is a home's choice to
# make rather than a default every fleet inherits. With the flag absent this
# delegates to the unchanged all-tasks authoritative proof.
#
# It exists because the first two are unreachable for a harness whose semantic
# busy state has no verified source: bin/fm-crew-state.sh can only answer unknown
# for such an adapter, crew_is_provably_working is therefore never satisfiable,
# and every worker turn boundary surfaced a wake with nothing to act on - the cost
# scaling with the number of workers in flight. Pane churn needs no harness
# cooperation, so it restores the absorb branch for those adapters without
# fabricating a busy verdict any adapter has not earned.
#
# The evidence is the one the pane-staleness backbone below already trusts for
# liveness: this compares a fresh capture against the .hash- marker that backbone
# recorded on the previous poll, which is why the derivation lives here with the
# marker format rather than in the shared classifier. Absorbing here DEFERS a wake
# rather than swallowing it, and the deferral is BOUNDED: a task's turn-ends may
# ride churn evidence for at most FM_TURNEND_CHURN_ABSORB_SECS, tracked per window
# in .churn-since-, after which the wake surfaces and the window restarts. The
# bound is what keeps churn from muting supervision outright. A pane that renders
# continuously - a clock, a spinner, a shell heartbeat, a harness that leaves a
# background renderer alive after its agent yields - never presents the two
# identical consecutive hashes the staleness backbone needs either, so without the
# bound a worker that had genuinely stopped behind such a renderer would be
# deferred here forever with no fallback path left to surface it. Churn and
# staleness read the same pane, so neither can be the other's only backstop.
# Within the bound, an ordinary crew that stops renders nothing more, its pane
# hash stops moving, and the staleness backbone surfaces it within a couple of
# polls; any captain-relevant status verb still surfaces immediately through
# signal_files_actionable. That is why this widens the proof instead of
# bounding the wake rate, which would have suppressed genuinely stopped workers.
#
# Every negative outcome returns 1, so absence of evidence surfaces exactly as
# before: any batch that references a secondmate, an unresolvable task, a task
# with no uniquely attributable recorded endpoint, no previous hash to compare
# against (nothing has been polled yet), a capture that fails or comes back empty,
# an exhausted deferral bound, and of course an unchanged pane. Any .status file
# also returns 1: an authored append is content the
# supervisor may need to read, so only the mechanical turn-end marker gets the
# fallback.
#
# NOT a pure read: one bounded pane capture per referenced task that lacks
# authoritative proof. Once EVERY task passes, each churn-proven pane's prior
# .stale- classification and wedge episode are cleared because churn begins a new
# quiet interval; retaining either would make the new interval inherit the prior
# one. The episode release goes through wedge_episode_end, so a cap that episode
# fired goes with the rest of its bookkeeping. Reached only for a non-afk,
# no-captain-verb signal, so it never runs on the ordinary per-wake path.
signal_turnend_panes_churned() {  # <file> ...
  [ -e "$CONFIG/turnend-churn-absorb" ] || return 1
  local f base task meta kind w key backend label terminal prev now since now_s absorb_secs marker age
  local rec_task task_index i j count hash_file hash_bytes created
  local max_absorb_secs=9223372036854775807
  local -a signal_tasks=() signal_statuses=() snapshot_tasks=() snapshot_kinds=()
  local -a snapshot_windows=() snapshot_keys=() snapshot_backends=() snapshot_labels=()
  local -a signal_indexes=() churn_indexes=() churned_keys=() missing_keys=() created_keys=()
  [ "$#" -gt 0 ] || return 1
  for f in "$@"; do
    base=${f##*/}
    case "$base" in
      *.status)     return 1 ;;
      *.turn-ended) task=${base%.turn-ended}; kind='turn-ended' ;;
      *)            return 1 ;;
    esac
    [ -n "$task" ] || return 1
    task_index=-1
    for ((i = 0; i < ${#signal_tasks[@]}; i++)); do
      [ "${signal_tasks[$i]}" = "$task" ] && { task_index=$i; break; }
    done
    if [ "$task_index" -lt 0 ]; then
      signal_tasks+=("$task")
      [ "$kind" = status ] && signal_statuses+=(1) || signal_statuses+=(0)
    elif [ "$kind" = status ]; then
      signal_statuses[task_index]=1
    fi
  done
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    rec_task=${meta##*/}
    rec_task=${rec_task%.meta}
    fm_meta_get "$meta" kind kind
    fm_meta_get "$meta" backend backend
    backend=${backend:-tmux}
    fm_meta_get "$meta" window w
    key=
    [ -z "$w" ] || window_key "$w" key
    label="fm-$rec_task"
    snapshot_tasks+=("$rec_task")
    snapshot_kinds+=("$kind")
    snapshot_windows+=("$w")
    snapshot_keys+=("$key")
    snapshot_backends+=("$backend")
    snapshot_labels+=("$label")
  done
  # These linear lookups deliberately support stock macOS Bash 3.2.57, enforced
  # by macos-stock-bash, and this repository uses no associative arrays in bin/
  # or tests/. A batch is normally one to three tasks and captures dominate its
  # cost; indexed lookup is the upgrade path if coalesced batches grow large.
  for task in "${signal_tasks[@]}"; do
    task_index=-1
    for ((i = 0; i < ${#snapshot_tasks[@]}; i++)); do
      [ "${snapshot_tasks[$i]}" = "$task" ] && { task_index=$i; break; }
    done
    [ "$task_index" -ge 0 ] || return 1
    w=${snapshot_windows[$task_index]}
    key=${snapshot_keys[$task_index]}
    [ -n "$w" ] && [ -n "$key" ] || return 1
    count=0
    for ((j = 0; j < ${#snapshot_keys[@]}; j++)); do
      [ "${snapshot_keys[$j]}" = "$key" ] && count=$((count + 1))
    done
    [ "$count" -eq 1 ] || return 1
    signal_indexes+=("$task_index")
  done
  for task_index in "${signal_indexes[@]}"; do
    [ "${snapshot_kinds[$task_index]}" != secondmate ] || return 1
  done
  for ((i = 0; i < ${#signal_tasks[@]}; i++)); do
    task=${signal_tasks[$i]}
    crew_is_provably_working "$task" && continue
    task_index=${signal_indexes[$i]}
    churn_indexes+=("$task_index")
  done
  [ "${#churn_indexes[@]}" -gt 0 ] || return 0
  [[ $TURNEND_CHURN_ABSORB_SECS =~ ^[1-9][0-9]*$ ]] || return 1
  if [ "${#TURNEND_CHURN_ABSORB_SECS}" -gt "${#max_absorb_secs}" ] \
    || { [ "${#TURNEND_CHURN_ABSORB_SECS}" -eq "${#max_absorb_secs}" ] \
      && [[ $TURNEND_CHURN_ABSORB_SECS -gt $max_absorb_secs ]]; }; then
    return 1
  fi
  absorb_secs=$((10#$TURNEND_CHURN_ABSORB_SECS))
  for task_index in "${churn_indexes[@]}"; do
    w=${snapshot_windows[$task_index]}
    key=${snapshot_keys[$task_index]}
    backend=${snapshot_backends[$task_index]}
    label=${snapshot_labels[$task_index]}
    hash_file="$STATE/.hash-$key"
    hash_bytes=$(LC_ALL=C wc -c 2>/dev/null < "$hash_file") || return 1
    hash_bytes=${hash_bytes//[[:space:]]/}
    [ "$hash_bytes" = 32 ] || return 1
    prev=$(cat "$hash_file" 2>/dev/null) || return 1
    [[ $prev =~ ^[0-9a-f]{32}$ ]] || return 1
    watcher_capture "$backend" "$w" 40 "$label" || return 1
    now=$WATCHER_CAPTURE
    [ -n "$now" ] || return 1
    [ "$(printf '%s' "$now" | hash_pane)" != "$prev" ] || return 1
    churned_keys+=("$key")
  done
  # Enforce the deferral bound BEFORE any .stale- state is touched, so a wake that
  # surfaces here leaves the staleness backbone's own classification alone.
  now_s=$(date +%s)
  for key in "${churned_keys[@]}"; do
    marker="$STATE/.churn-since-$key"
    if [ ! -e "$marker" ]; then
      [ ! -L "$marker" ] || return 1
      missing_keys+=("$key")
      continue
    fi
    since=$(cat "$marker" 2>/dev/null) || return 1
    [[ $since =~ ^(0|[1-9][0-9]*)$ ]] || return 1
    if [ "${#since}" -gt "${#now_s}" ] \
      || { [ "${#since}" -eq "${#now_s}" ] && [[ $since > $now_s ]]; }; then
      return 1
    fi
    age=$((10#$now_s - 10#$since))
    if [ "$age" -ge "$absorb_secs" ]; then
      rm -f "$marker"
      return 1
    fi
  done
  for key in "${missing_keys[@]+"${missing_keys[@]}"}"; do
    marker="$STATE/.churn-since-$key"
    if (set -C; printf '%s' "$now_s" > "$marker") 2>/dev/null; then
      created_keys+=("$key")
      continue
    fi
    for created in "${created_keys[@]+"${created_keys[@]}"}"; do
      rm -f "$STATE/.churn-since-$created"
    done
    return 1
  done
  for key in "${churned_keys[@]}"; do
    if ! rm -f "$STATE/.stale-$key" || ! wedge_episode_end "$key"; then
      for created in "${created_keys[@]+"${created_keys[@]}"}"; do
        rm -f "$STATE/.churn-since-$created"
      done
      return 1
    fi
  done
  return 0
}

# Optional installation notification: one accepted alert per visible login-error
# episode and endpoint, surviving watcher re-arms. A successful clean capture
# rearms it; failed captures/delivery do not. No model or extra service is used.
# Uses fm-notify.py's config/notification-command.json or the installation's
# FM_NOTIFICATION_COMMAND_FILE override; delivery remains installation-owned.
login_expiry_notice() {  # <backend> <target> <label> <capture>
  local backend=$1 target=$2 label=$3 text=$4 provider action marker
  local title='login expired' event=login-expired previous=''
  marker="$STATE/.login-expired-$(window_key "$backend-$target")"
  text=$(printf '%s' "$text" | tr '\n\r' '  ' | tr '[:upper:]' '[:lower:]')
  case "$text" in
    *'login expired · please run /login'*) provider=Claude; action='run /login in that session' ;;
    *'your access token could not be refreshed'*'please '*'sign in again.'*)
      provider=Codex; action='run codex logout, then codex login' ;;
    *'connector tools are not available'*|*'connector tools unavailable'*)
      provider=Connector
      title='tools unavailable'
      event=connector-unavailable
      action='identify the service host and check whether this worker has the required connector before relaunching' ;;
    *'refresh token'*'invalid'*|*'invalid'*'refresh token'*|*'refresh token'*'expired'*|*'invalid_grant'*|*'login expired'*)
      provider=Connector; action='identify the service host, renew the affected service login in that session, then retry the required access check' ;;
    *) rm -f -- "$marker"; return 0 ;;
  esac
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    [ -f "$marker" ] && [ ! -L "$marker" ] || return 0
    IFS= read -r previous < "$marker" || :
    # An empty marker is the legacy receipt for an accepted login notice.
    [ "${previous:-login-expired}" != "$event" ] || return 0
  fi
  text=$(printf '%s' "$provider $title: $label ($target). $action." | cut -c1-240)
  if python3 "$SCRIPT_DIR/fm-notify.py" --home "$FM_HOME" \
    --command-file "${FM_NOTIFICATION_COMMAND_FILE:-$CONFIG/notification-command.json}" \
    --event "$event" --text "$text"; then
    fm_primary_wake_record "$marker" "$event"
  else
    triage_log "$event notification failed: $label ($target)"
  fi
}

login_expiry_tick() {
  [ -f "${FM_NOTIFICATION_COMMAND_FILE:-$CONFIG/notification-command.json}" ] || return 0
  # Each capture is one backend call per pane, 9-15 s a pass on a loaded host,
  # so the scan runs at most every FM_LOGIN_EXPIRY_SECS: an expired login waits
  # for a person to sign in again anyway.
  [ "$(age_of "$STATE/.login-expiry-tick")" -ge "${FM_LOGIN_EXPIRY_SECS:-300}" ] || return 0
  touch "$STATE/.login-expiry-tick" 2>/dev/null || :
  local target backend w
  # Only a positively discovered primary, never the legacy fallback target.
  if target=$(discover_supervisor_target); then
    backend=$(discover_supervisor_backend) || return 0
    if watcher_capture "$backend" "$target" 40; then
      login_expiry_notice "$backend" "$target" primary "$WATCHER_CAPTURE"
    fi
  fi
  while IFS= read -r w; do
    backend=$(window_backend "$w")
    if watcher_capture "$backend" "$w" 40 "$(window_label "$w")"; then
      login_expiry_notice "$backend" "$w" "$(window_to_task "$w" "$STATE")" "$WATCHER_CAPTURE"
    fi
  done < <(recorded_windows)
}

recorded_windows() {
  local meta w seen=
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    [ ! -f "${meta%.meta}.parked" ] || continue
    fm_backend_target_of_meta "$meta" w || continue
    case "$seen" in
      *"|$w|"*) continue ;;
    esac
    seen="$seen|$w|"
    printf '%s\n' "$w"
  done
}

# Print the oldest structurally valid ACTIONABLE row in a local secondmate's
# foreign queue. A stale recheck that explicitly identifies itself as a declared
# external-wait pause is not evidence that the mate's wake loop is stuck: the
# pause cadence already owns that bounded visibility, and blocked waits remain
# actionable because they do not carry this declaration. This is a read-only
# observation: the receiving home owns acknowledgement and this parent never
# changes the row or the foreign queue.
secondmate_oldest_queue_row() {  # <queue-path>
  local queue=$1
  [ -f "$queue" ] && [ ! -L "$queue" ] || return 0
  awk -F '\t' '
    function declared_external_pause(kind, payload) {
      return kind == "stale" \
        && payload ~ /^stale: .*\(paused [0-9]+s, awaiting external - declared (pause,|paused\))/
    }
    NF >= 5 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ \
      && !declared_external_pause($3, $5) {
      if (!found || $2 < seq) {
        found = 1
        seq = $2
        row = $0
      }
    }
    END { if (found) print row }
  ' "$queue" 2>/dev/null || true
}

# 0 iff <task> is demonstrably inside an active turn, through the watcher's own
# busy-state knowledge: an exact busy verdict from the semantic contract, bounded
# by the same BUSY_TURN_MAX_SECS that stops a busy pane from proving liveness
# forever. A mate mid-turn has not stopped draining its queue - it simply drains
# between turns - so this gate, not the elapsed interval, is what separates a
# healthy mate from a frozen wake loop. The bound is measured on <idle>, how long
# the queue's drain position has not moved, because a mate's turns end in its own
# home and this home holds no completed-turn evidence to age them by
# (busy_turn_over_age, whose spawn-record fallback would age every mate from its
# launch). Any absence of proof (no window, a failed capture, an idle or unknown
# verdict, a queue frozen past the bound) is NOT an active turn, so a frozen
# queue still escalates.
secondmate_in_active_turn() {  # <window> <idle>
  local w=$1 idle=$2 tail40
  [ -n "$w" ] || return 1
  [ "$idle" -lt "$BUSY_TURN_MAX_SECS" ] || return 1
  watcher_capture "$(window_backend "$w")" "$w" 40 "$(window_label "$w")" || return 1
  tail40=$WATCHER_CAPTURE
  window_is_busy "$w" "$tail40"
}

# Set SECONDMATE_BUSY_CLASS to the first token of the semantic busy
# classification for <window>: busy, idle, unknown, or dead. Capture failure and
# a missing window are unknown, never idle. Empty inbox and a fresh watcher
# beacon are not consulted. Call it directly, never in $(...), so its pane
# capture runs in the watcher's own shell.
SECONDMATE_BUSY_CLASS=
secondmate_busy_class() {  # <window>
  local w=$1 task meta tail40 verdict
  SECONDMATE_BUSY_CLASS=unknown
  task=$(window_to_task "$w" "$STATE")
  meta="$STATE/$task.meta"
  if [ -z "$w" ] || [ -z "$task" ] || [ ! -f "$meta" ]; then
    return 0
  fi
  watcher_capture "$(window_backend "$w")" "$w" 40 "$(window_label "$w")" || return 0
  tail40=$WATCHER_CAPTURE
  verdict=$(fm_busy_classify_meta "$meta" "$task" "$STATE" "$tail40")
  SECONDMATE_BUSY_CLASS=${verdict%% *}
}

# 0 iff a child ring is authorized: exact idle, a live agent, and a composer
# that is not proven pending. Busy, unknown, dead, missing, and pending
# composer all refuse, so a Kimi or Claude pane without an exact idle
# verdict is never typed into.
secondmate_idle_ring_safe() {  # <window>
  local w=$1 backend agent_state cstate
  [ -n "$w" ] || return 1
  secondmate_busy_class "$w"
  [ "$SECONDMATE_BUSY_CLASS" = idle ] || return 1
  backend=$(window_backend "$w")
  agent_state=$(fm_backend_agent_state "$backend" "$w" 2>/dev/null || true)
  [ "$agent_state" = alive ] || return 1
  cstate=$(fm_backend_composer_state "$backend" "$w" "$(window_label "$w")" 2>/dev/null) || cstate=unknown
  [ "$cstate" != pending ] || return 1
  return 0
}

# Write one fire-and-forget drain steer and ring the child's doorbell. The
# steer carries the same from-firstmate fire-and-forget carrier fm-send uses
# for a secondmate (marker, then delivery=<16-hex-id>, then the text), so the
# mate reads it as a parent request that expects no reply, never as captain
# intervention. The worker's ordinary wake-handling turn drains its own home's
# wake queue; this parent never rewrites that foreign queue. 0 iff the ring
# call returned 0.
secondmate_ring_to_drain() {  # <task> <window>
  local task=$1 w=$2 rec backend delivery_id
  backend=$(window_backend "$w")
  delivery_id=$(LC_ALL=C od -An -v -tx1 -N 8 /dev/urandom 2>/dev/null | tr -d ' \n') || return 1
  case "$delivery_id" in ''|*[!0-9a-f]*) return 1 ;; esac
  [ "${#delivery_id}" -eq 16 ] || return 1
  rec=$(fm_task_inbox_write "$STATE" "$task" \
    "${FM_FROMFIRST_MARK}delivery=${delivery_id} Drain pending rows in this home's wake queue, then resume idle supervision." \
    fire-and-forget) || return 1
  fm_task_inbox_ring "$backend" "$w" "$rec" "$(window_label "$w")"
}

# Surface one durable parent check when the foreign queue's drain position has
# not moved for the bounded interval. The progress marker records that position
# as the same epoch-sequence row identity the stall receipts use, so the timer
# restarts whenever a different row becomes the oldest actionable one - as the
# mate drains, and as a queue reprovisioned under the same task id starts its
# own generation of rows at whatever sequence it restarts, and neither is a
# continued no-progress episode; row creation time belongs to that identity but
# never to the interval. A moved position ends an alerted episode and starts a
# new observation interval, so a newly-oldest row cannot alert immediately while
# a later genuine freeze remains visible. A mate demonstrably inside an active
# turn defers its escalation, but only while this same interval is under
# BUSY_TURN_MAX_SECS, so a turn that never ends cannot hide a frozen queue.
# A mate whose busy class is exactly idle, whose agent is alive, and whose
# composer is not pending is rung once so its own home can drain, and the
# parent notification is withheld until that same row stays frozen for another
# stall interval. Unknown, busy-over-bound, and ring-unsafe panes keep the
# parent alarm. Empty inbox and a fresh child beacon are not idle proof.
# Receipts close the append-before-marker crash window without changing the
# foreign queue.
secondmate_wake_stall_tick() {
  local now=$(( $(date +%s) )) threshold=$SECONDMATE_WAKE_STALL_SECS
  local meta task kind remote_host home queue row epoch seq row_key marker progress_marker ring_marker progress observed_at observed_key
  local receipt receipt_dir notify_key queued idle reason episode_alerted already_rung w
  # Endpoint metadata admits this queue-loop check; secondmate-liveness owns registered mates whose endpoint is missing or dead.
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    fm_meta_get "$meta" kind kind
    [ "$kind" = secondmate ] || continue
    fm_meta_get "$meta" remote_host remote_host
    [ -z "$remote_host" ] || continue
    task=${meta##*/}
    task=${task%.meta}
    case "$task" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
    fm_meta_get "$meta" home home
    [ -n "$home" ] || continue
    [ -f "$home/.fm-secondmate-home" ] && [ ! -L "$home/.fm-secondmate-home" ] || continue
    [ "$(cat "$home/.fm-secondmate-home" 2>/dev/null || true)" = "$task" ] || continue
    queue="$home/state/.wake-queue"
    row=$(secondmate_oldest_queue_row "$queue")
    marker="$STATE/.secondmate-wake-stall-$task"
    progress_marker="$STATE/.secondmate-wake-progress-$task"
    ring_marker="$STATE/.secondmate-wake-ring-$task"
    receipt_dir="$STATE/.secondmate-wake-stall-receipts/$task"
    if [ -z "$row" ]; then
      rm -f "$marker" "$progress_marker" "$ring_marker"
      if [ -e "$receipt_dir" ] || [ -L "$receipt_dir" ]; then
        [ -d "$receipt_dir" ] && [ ! -L "$receipt_dir" ] || return 1
        rm -rf -- "$receipt_dir" || return 1
      fi
      continue
    fi
    IFS=$'\t' read -r epoch seq _row_kind _row_key _row_payload <<EOF
$row
EOF
    case "$epoch" in ''|*[!0-9]*) continue ;; esac
    case "$seq" in ''|*[!0-9]*) continue ;; esac
    row_key="$epoch-$seq"
    episode_alerted=0
    if [ -e "$marker" ] || [ -L "$marker" ]; then
      [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
      episode_alerted=1
    fi
    progress=$(cat "$progress_marker" 2>/dev/null || true)
    observed_at=${progress%%[[:space:]]*}
    observed_key=${progress#*[[:space:]]}
    if [ "$observed_at" = "$progress" ]; then
      observed_key=
    else
      observed_key=${observed_key%%[[:space:]]*}
    fi
    case "$observed_at" in ''|*[!0-9]*) observed_at= ;; esac
    case "$observed_key" in ''|*[!0-9-]*) observed_key= ;; esac
    if [ -z "$observed_at" ] || [ -z "$observed_key" ] \
      || [ "$now" -lt "$observed_at" ] || [ "$row_key" != "$observed_key" ]; then
      fm_wake_secondmate_progress_marker_write "$task" "$now" "$row_key" || return 1
      [ "$episode_alerted" -eq 0 ] || rm -f "$marker" || return 1
      rm -f "$ring_marker" || return 1
      continue
    fi
    [ "$episode_alerted" -eq 0 ] || continue
    idle=$((now - observed_at))
    [ "$idle" -ge "$threshold" ] || continue
    w=$(fm_backend_target_of_meta "$meta")
    ! secondmate_in_active_turn "$w" "$idle" || continue
    already_rung=0
    if [ -e "$ring_marker" ] || [ -L "$ring_marker" ]; then
      [ -f "$ring_marker" ] && [ ! -L "$ring_marker" ] || return 1
      [ "$(cat "$ring_marker" 2>/dev/null || true)" = "$row_key" ] && already_rung=1
    fi
    if [ "$already_rung" -eq 0 ] && secondmate_idle_ring_safe "$w"; then
      if secondmate_ring_to_drain "$task" "$w"; then
        fm_wake_secondmate_ring_marker_write "$task" "$row_key" || return 1
        fm_wake_secondmate_progress_marker_write "$task" "$now" "$row_key" || return 1
        continue
      fi
    fi
    receipt="$receipt_dir/$row_key"
    if [ "$(cat "$receipt" 2>/dev/null || true)" = "$row_key" ]; then
      fm_wake_secondmate_stall_marker_write "$task" "$row_key" || return 1
      continue
    fi
    notify_key="secondmate-wake-loop-$task-$row_key"
    secondmate_publication_begin || return 1
    reason="check: secondmate wake-loop stalled: mate=$task row=$seq idle=${idle}s"
    queued=$(fm_wake_queued_keys check)
    if ! printf '%s\n' "$queued" | grep -Fx "$notify_key" >/dev/null 2>&1; then
      watch_event_append check "$notify_key" "$reason" || return 1
    fi
    fm_wake_secondmate_stall_receipt_write "$task" "$row_key" || return 1
    fm_wake_secondmate_stall_marker_write "$task" "$row_key" || return 1
    wake "$reason"
  done
  return 0
}

# A successful append precedes the batch's wake hint. Keep the foreground
# from offering a generic reminder in between, including while another
# endpoint is still being checked. A dead producer never hides its rows.
secondmate_publication_begin() {
  [ "${WATCHER_STAGE_NAME:-}" = secondmates ] || return 0
  [ "${secondmate_publishing:-0}" = 0 ] || return 0
  fm_primary_wake_record "$STATE/.watch-secondmate-publishing" "$WATCHER_STAGE_OWNER" || return 1
  secondmate_publishing=1
}

secondmate_publishing_now() {
  [ -s "$STATE/.watch-secondmate-publishing" ] && pause_operation_running "$STATE/.watch-stage-secondmates.lock"
}

# The ordinary-supervision half of the secondmate liveness guarantee, paired
# with bin/fm-bootstrap.sh's session-start sweep over the shared library in
# bin/fm-secondmate-liveness-lib.sh (which owns the state contract, the remote
# probe rules, the kill ordering, and the guarded relaunch). On a bounded
# cadence each registered mate's recorded endpoint is probed once; only a
# recovery-grade `dead` or `missing` verdict relaunches, every relaunch
# (success or failure) becomes exactly one durable `check` wake row, and every
# other verdict lands only in the triage log. The tick finishes every mate's
# bounded recovery before it wakes once on the first outcome; the drain
# surfaces every queued row. A mate that keeps
# dying is parked after SECONDMATE_LIVENESS_MAX_ATTEMPTS ledgered attempts
# inside SECONDMATE_LIVENESS_WINDOW_SECS: the bound marker wakes once, further
# probes stay silent, and a later live probe ledgers a `rearmed` row and clears
# the marker so a manually recovered mate rejoins the guarantee with a full
# budget. The per-mate liveness lock serializes this tick against a concurrent
# session-start sweep, so neither side can kill or re-probe an endpoint the
# other is mid-relaunch on.
secondmate_liveness_tick() {
  local tick_marker="$STATE/.secondmate-liveness-tick"
  [ "$(age_of "$tick_marker")" -ge "$SECONDMATE_LIVENESS_SECS" ] || return 0
  touch "$tick_marker" || return 1
  local now=$(( $(date +%s) )) meta id kind
  local bound_marker attempts notify_key reason queued err first_reason='' failed=0 away_marker returned
  for meta in "$STATE"/*.meta; do
    [ -e "$meta" ] || continue
    fm_meta_get "$meta" kind kind
    [ "$kind" = secondmate ] || continue
    id=${meta##*/}
    id=${id%.meta}
    case "$id" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
    away_marker="$STATE/.secondmate-unreachable-$id"
    if [ -e "$away_marker" ] && [ "$(age_of "$away_marker")" -lt "$SECONDMATE_UNREACHABLE_SECS" ]; then
      continue
    fi
    fm_secondmate_liveness_lock "$id" || continue
    fm_secondmate_liveness_probe "$meta" "$id" poll
    returned=0
    if [ "${FM_SM_LIVE_UNREACHABLE:-0}" = 1 ]; then
      touch "$away_marker" || true
    elif [ -e "$away_marker" ]; then
      rm -f -- "$away_marker"
      returned=1
    fi
    bound_marker="$STATE/.secondmate-relaunch-bound-$id"
    reason='' notify_key='' err=''
    case "$FM_SM_LIVE_STATUS" in
      relaunchable)
        if [ -e "$bound_marker" ] || [ -L "$bound_marker" ]; then
          :
        elif ! attempts=$(fm_secondmate_liveness_recent_attempts "$id" "$SECONDMATE_LIVENESS_WINDOW_SECS"); then
          err="relaunch ledger is unreadable; endpoint left $FM_SM_LIVE_STATE"
        elif [ "$attempts" -ge "$SECONDMATE_LIVENESS_MAX_ATTEMPTS" ]; then
          if printf '%s\t%s\n' "$now" "$FM_SM_LIVE_STATE" > "$bound_marker"; then
            reason="check: secondmate $id auto-relaunch paused after $SECONDMATE_LIVENESS_MAX_ATTEMPTS attempts in ${SECONDMATE_LIVENESS_WINDOW_SECS}s; endpoint still $FM_SM_LIVE_STATE - relaunch it manually or retire the route"
            notify_key="secondmate-relaunch-bound-$id"
          else
            err="relaunch park marker could not be written; endpoint left $FM_SM_LIVE_STATE"
          fi
        elif fm_secondmate_liveness_relaunch "$meta" "$id" "$SECONDMATE_LIVENESS_TIMEOUT"; then
          reason="check: secondmate $id auto-relaunched after $FM_SM_LIVE_CAUSE ($FM_SM_LIVE_WHERE)"
          notify_key="secondmate-relaunch-$id-$now"
        elif [ "$FM_SM_LIVE_STATUS" = skipped ]; then
          err=$FM_SM_LIVE_REASON
        else
          reason="check: secondmate $id auto-relaunch failed after $FM_SM_LIVE_CAUSE: $(fm_sm_live_first_line "$FM_SM_LIVE_OUT")"
          notify_key="secondmate-relaunch-failed-$id-$now"
        fi
        ;;
      alive)
        if [ -e "$bound_marker" ] || [ -L "$bound_marker" ]; then
          if ! fm_secondmate_liveness_ledger_add "$id" rearmed; then
            err="relaunch ledger is unwritable; auto-relaunch stays paused"
          elif ! rm -f "$bound_marker"; then
            err="relaunch park marker could not be cleared; auto-relaunch stays paused"
          else
            triage_log "secondmate $id live again; auto-relaunch pause cleared"
          fi
        fi
        ;;
      skipped)
        triage_log "secondmate $id liveness: $FM_SM_LIVE_REASON"
        ;;
    esac
    # A host that was away answers again, so work held for its absence (such
    # as a pause ordered while it was in use elsewhere) can resume now.
    if [ "$returned" = 1 ] && [ -z "$reason" ]; then
      reason="check: secondmate $id host answers again after being unreachable; resume work held while it was away"
      notify_key="secondmate-reachable-$id-$now"
    fi
    if [ -n "$reason" ]; then
      secondmate_publication_begin || { fm_secondmate_liveness_unlock "$id"; return 1; }
      queued=$(fm_wake_queued_keys check)
      if printf '%s\n' "$queued" | grep -Fx "$notify_key" >/dev/null 2>&1 \
        || watch_event_append check "$notify_key" "$reason"; then
        [ -n "$first_reason" ] || first_reason=$reason
      else
        err="check wake row could not be queued: $reason"
      fi
    fi
    fm_secondmate_liveness_unlock "$id"
    if [ -n "$err" ]; then
      echo "watcher: secondmate $id liveness: $err" >&2
      # Preserve a per-mate diagnostic even when another mate succeeds and
      # the producer exits normally to deliver its wake.
      case "$err" in
        "relaunch ledger is unreadable;"*|"check wake row could not be queued:"*)
          watcher_write_memo "$STATE/.watch-stage-secondmates-$id.error" \
            "${WATCHER_STAGE_OWNER:-}"$'\t'"${err%%[;:]*}" ;;
      esac
      triage_log "secondmate $id liveness error: $err" || true
      failed=1
    fi
  done
  [ -z "$first_reason" ] || wake "$first_reason"
  [ "$failed" -eq 0 ]
}

# Consecutive wedge-escalation count for a window past FM_WEDGE_DEMAND_INSPECT_COUNT
# (default 3): a pane that keeps re-wedging on the SAME stale hash - each
# escalation gets absorbed again as "still working" one poll later, since the
# hash never changes - can otherwise repeat forever with no signal that this is
# no longer a one-off. At the threshold, wedge_timer_check appends a
# "demand-deep-inspection" marker to the wake payload so the wake reason itself
# (not just repetition the supervisor has to notice on its own) forces a closer
# look instead of another routine supervision resume. Reset wherever a window's
# pane/hash state resets to genuinely active (see the two rm-on-reset call sites
# below).
FM_WEDGE_DEMAND_INSPECT_COUNT=${FM_WEDGE_DEMAND_INSPECT_COUNT:-3}

# Bounds for the opt-in operator guard consult (wedge_guard_evidence): seconds
# one guard may run before it is treated as no answer, and consecutive windows
# a CRITICAL answer may defer before the escalation fires anyway. Read only
# where config/wedge-evidence-guards exists.
FM_WEDGE_GUARD_TIMEOUT_SECS=${FM_WEDGE_GUARD_TIMEOUT_SECS:-5}
FM_WEDGE_GUARD_DEFER_MAX=${FM_WEDGE_GUARD_DEFER_MAX:-3}

# _wedge_cap_int: normalize a numeric value that is about to reach a bash
# comparison or an arithmetic expansion into one bash handles correctly.
#
# bash's `test` cannot compare a decimal integer outside its own range: the
# comparison ERRORS and is read as false, so an operator value such as
# 99999999999999999999 would silently disable the very ceiling it is meant to
# bound, and would make the cap marker and the rollback sentinel expire at
# once. The same value inside an arithmetic expansion wraps around silently
# instead of erroring, so a count read back from the state dir would come out
# negative. The accepted range is therefore bounded HERE, at the one place
# each value is read, and everything outside it - a non-digit, a value bash
# cannot compare, or a value below the setting's minimum - takes the caller's
# documented default. Values are accepted below 10^18, so the arithmetic the
# watcher does on them (a difference of two timestamps, a count plus one)
# cannot overflow either.
# _wedge_cap_int <out-var> <raw> <default> <min>
_wedge_cap_int() {
  local out=$1 raw=$2 default=$3 min=$4 stripped
  case "$raw" in
    ''|*[!0-9]*)
      printf -v "$out" '%s' "$default"
      return 0
      ;;
  esac
  # Leading zeros carry no value and would make the digit count below a lie.
  stripped=${raw#"${raw%%[!0]*}"}
  [ -n "$stripped" ] || stripped=0
  if [ "${#stripped}" -gt 18 ] || [ "$stripped" -lt "$min" ]; then
    printf -v "$out" '%s' "$default"
    return 0
  fi
  printf -v "$out" '%s' "$stripped"
}

# Upper bound on consecutive wedge escalations for a single (window) before a
# PERMANENTLY-WEDGED wake is emitted and the window-scoped cap marker is written.
# Disabled by default (0): the unconfigured path keeps the existing
# escalates-every-STALE_ESCALATE_SECS behavior, so this never changes anything
# unless the captain sets it. Past the bound the wake is published once and the
# cap marker silences further wakes for this WINDOW until FM_CAP_HORIZON_SECS
# elapses, the crew resumes (the marker is per-window wedge bookkeeping and is
# cleared with the rest of it), or the operator manually removes it.
FM_WEDGE_MAX_ESCALATIONS=${FM_WEDGE_MAX_ESCALATIONS:-0}
_wedge_cap_int FM_WEDGE_MAX_ESCALATIONS "$FM_WEDGE_MAX_ESCALATIONS" 0 0
# Cap marker lifetime: how long the window-scoped cap marker silences the wedge
# path after a cap fire. Re-fires after this horizon elapses.
FM_CAP_HORIZON_SECS=${FM_CAP_HORIZON_SECS:-86400}
_wedge_cap_int FM_CAP_HORIZON_SECS "$FM_CAP_HORIZON_SECS" 86400 1
# How long a rollback-failure sentinel silences the wedge path before the
# sentinel expires and a normal re-escalation is allowed again. A value of 0
# would let the wedge re-fire immediately under persistent fs failure, which
# is the queue-flood behavior this setting exists to bound.
FM_ROLLBACK_SENTINEL_TTL_SECS=${FM_ROLLBACK_SENTINEL_TTL_SECS:-3600}
_wedge_cap_int FM_ROLLBACK_SENTINEL_TTL_SECS "$FM_ROLLBACK_SENTINEL_TTL_SECS" 3600 1

# Healthy panes reset the same episode markers every poll. Avoid spawning rm
# when none are present, while still removing dangling links and letting rm
# report errors if the state directory cannot be searched.
watch_remove_markers() {
  local marker
  for marker in "$@"; do
    if [ -e "$marker" ] || [ -L "$marker" ]; then
      rm -f -- "$@"
      return
    fi
  done
  [ -x "$STATE" ] || rm -f -- "$@"
}

# _wedge_cap_markers_clear: drop every cap marker a fired cap wrote for one
# window - the window-scoped cap marker, the terminal-row episode marker, and the
# rollback-failure sentinel. Owned by wedge_episode_end below, the one call that
# ends a wedge episode, so a crew that resumes and wedges again escalates from
# scratch rather than inheriting a window an earlier episode left silent. The
# cap-fire route is the one caller that keeps these markers instead of calling it
# here: they are the ceiling it has just published, so the episode it ends must
# leave them standing. The away-posture first sight is the one caller that
# releases them WITHOUT ending an episode, and says so at its own call site.
# _wedge_cap_markers_clear <window-key>
_wedge_cap_markers_clear() {
  local key=$1
  watch_remove_markers "$STATE/.wedge-permanent-$key" \
    "$STATE/.wedge-terminal-queued-$key" \
    "$STATE/.wedge-rollback-failed-$key"
}

# wedge_episode_end: THE choke point for ENDING a wedge episode.
#
# .stale-since-<key> is the marker that defines one, and the boundary where a
# window stops counting as wedged is where the cap that episode fired has to go,
# so every route that ends an episode calls this: a pane that leaves the stale
# path, a declared wait and its lift, a first-sight absorb, a surface, and the
# turn-end churn absorb. The cap release is then structural rather than a list of
# sites to keep in step - a new episode-ending route is one call, and it cannot
# drop the episode marker without dropping the cap with it.
#
# One first-sight route is not an episode end: the away-posture branch, where the
# away daemon owns the one-shot per stale hash. It classifies a fresh render
# without arming or dropping any wedge timer - the first poll after the
# away-posture record goes picks the episode it was already in back up on that
# hash - so it releases the cap markers alone, through
# _wedge_cap_markers_clear. Dropping the timer and count there would leave a hash
# the daemon already surfaced with no wedge timer behind it at all.
#
# Non-zero when a reset could not be written, so a caller that has to undo an
# absorb of its own on a failed reset (signal_turnend_panes_churned) can see it.
#
# The ladder's own timer reset inside wedge_timer_check is deliberately NOT an
# episode end and keeps its own removal of the marker: that pane is still wedged,
# and its escalation count must keep climbing.
#
# keep-count=1 marks a call site whose pre-cap shape kept the escalation
# counter instead of resetting it - the first-sight stale SURFACES, where
# upstream dropped the wedge timer (or re-armed it) and left the count
# standing, so a pane that surfaced there and wedged again resumed the ladder
# where it had left off. The count is cap state, so at those sites it still
# resets under a configured cap: an episode boundary includes the count
# restart, and that is what lets a re-wedged window escalate from 1 again past
# a released marker. With the cap at its default 0 the counter is left exactly
# as the pre-cap watcher left it, so a home that has not configured anything
# keeps today's ladder unchanged - a stuck pane still reaches the
# demand-deep-inspection prompt on the same rung it always did.
#
# The other episode-ending routes are NOT keep-count sites: the pre-cap
# watcher reset the count there too (the declared-wait absorb, the turn-end
# churn absorb, the busy-pane and hash-change resets, and the provably-working
# absorb, whose clear_pause_tracking removed it), so those keep resetting it
# in both postures.
#
# keep-cap=1 is the cap-fire route itself. It ends the episode and resets the
# escalation count itself, but the cap markers it has just written are the whole
# point of that route and outlive the episode they silenced - that is what holds
# the window quiet until the horizon, a recovery, or the operator intervenes.
# wedge_episode_end <window-key> [keep-cap] [keep-count]
wedge_episode_end() {
  local key=$1 keep_cap=${2:-0} keep_count=${3:-0} status=0
  if [ "$keep_cap" = 1 ]; then
    watch_remove_markers "$STATE/.stale-since-$key" || status=1
  else
    if [ "$keep_count" = 1 ] && [ "$FM_WEDGE_MAX_ESCALATIONS" -eq 0 ]; then
      watch_remove_markers "$STATE/.stale-since-$key" || status=1
    else
      watch_remove_markers "$STATE/.stale-since-$key" "$STATE/.wedge-escalations-$key" || status=1
    fi
    _wedge_cap_markers_clear "$key" || status=1
  fi
  return "$status"
}

# _wedge_cap_marker_stands: 0 while the cap marker a fired cap wrote for this
# WINDOW is still inside FM_CAP_HORIZON_SECS, 1 once it is absent or expired.
# The cap is window-scoped by design, so this one marker is the whole ceiling:
# a pane that rebuilds its escalation counter on a fresh hash is silenced by
# the same marker a static one is, which is the loop this cap exists to stop.
# An expired marker is deliberately left on disk for the cap-fire path to
# overwrite; it simply no longer silences anything, which is what lets a fresh
# wedge re-fire past the horizon.
# _wedge_cap_marker_stands <window-key>
_wedge_cap_marker_stands() {
  local _wkey=$1 _now _ts
  [ -e "$STATE/.wedge-permanent-$_wkey" ] || return 1
  fm_epoch_seconds_to _now
  _ts=$(cat "$STATE/.wedge-permanent-$_wkey" 2>/dev/null || true)
  _wedge_cap_int _ts "$_ts" 0 0
  [ $(( _now - _ts )) -lt "$FM_CAP_HORIZON_SECS" ]
}

# _wedge_cap_terminal_append: publish one terminal PERMANENTLY-WEDGED row per
# wedge EPISODE for a window. The row is written BEFORE the cap markers, because
# a wedge the operator cannot see is worse than a repeated one; the repeat is
# bounded here instead. A marker write that keeps failing rolls the cap state
# back, so the cap re-accumulates and re-fires every cycle, and without this
# predicate each of those cycles would append its own terminal row.
# The suppression is episode-scoped, not window-scoped: the cap markers are
# released on every legitimate episode-ending reset, so an unacknowledged row
# from an earlier episode must not silence the next episode's row. The episode
# marker .wedge-terminal-queued-<key> records which episode published the row
# and is cleared with the rest of the cap state; the durable queue stays the
# authority, because the marker only narrows the match to the episode that
# published it and can never on its own answer yes. The marker is written
# BEFORE the suppression check so a state dir that permits the queue append but
# refuses to create the marker is known here rather than discovered after a row
# has already gone out: the same queue check then runs window-scoped instead of
# being skipped, so an unwritable marker can never widen into one terminal row
# per cap cycle. Writing the marker ahead of the append cannot swallow the
# append's retry, because the queue rather than the marker decides, and a failed
# append left no row for it to match. The check, the marker write and the append
# share the wake-queue append lock, so no concurrent publisher can slip a second
# terminal row between them. Returns 0 having appended, 3 when an
# unacknowledged terminal row already stands for THIS episode (or, where the
# marker is unwritable, for this window) and the append was skipped, 4 when the
# append lock itself could not be taken or held, and the append's own status
# otherwise.
# _wedge_cap_terminal_append <window> <window-key> <reason>
_wedge_cap_terminal_append() {
  local _win=$1 _wkey=$2 _reason=$3 _status=0 _queued _degraded=0 _had=0 _now
  _queued="$STATE/.wedge-terminal-queued-$_wkey"
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 4
  if [ -e "$_queued" ]; then
    _had=1
  elif ! { fm_epoch_seconds_to _now; printf '%s\n' "$_now" > "$_queued"; } 2>/dev/null; then
    _degraded=1
    triage_log "wedge cap for $_win could not record its episode terminal marker; duplicate suppression falls back to the queue check alone for this window"
  fi
  if [ "$_had" -eq 1 ] || [ "$_degraded" -eq 1 ]; then
    if fm_wake_queued_carries_locked check "$_win" PERMANENTLY-WEDGED; then
      fm_lock_release "$FM_WAKE_QUEUE_LOCK" || return 4
      return 3
    fi
  fi
  fm_wake_append_locked check "$_win" "$_reason" || _status=$?
  if [ "$_status" -ne 0 ]; then
    rm -f "$_queued"
  fi
  fm_lock_release "$FM_WAKE_QUEUE_LOCK" || [ "$_status" -ne 0 ] || _status=4
  return "$_status"
}

# _wedge_cap_rollback: reset the per-window wedge state after a failed
# cap-state write so the next poll re-accumulates from escalation 1 instead of
# inheriting the saturated counter and an expired stale timer that would
# amplify a single write failure into a wake-queue flood. On rollback
# failure a transient `.wedge-rollback-failed-<key>` sentinel is written so
# the wedge path stays silent for FM_ROLLBACK_SENTINEL_TTL_SECS; the top of
# wedge_timer_check checks it before any wake or marker logic runs, consulting
# only the dead-endpoint probe on that silenced path.
# [silence]=1 is the escalation-count route, where a reset that itself succeeded
# is not enough to return cleanly: resetting the counter cannot restore the count
# its failed write lost, so the ceiling that count bounds stays unenforceable and
# the sentinel is written anyway - that route therefore never returns 0. Returns 0
# on a clean reset (default route only), 1 when the sentinel was written, and 2
# when not even the sentinel could be written.
# _wedge_cap_rollback <key> <escalation-file> <since-file> [silence]
_wedge_cap_rollback() {
  local _key=$1 _esc=$2 _since=$3 _silence=${4:-0} _failed=0 _sentinel _sentinel_rc=0 _now
  fm_epoch_seconds_to _now
  _wedge_cap_int _now "$_now" 0 0
  { : > "$_esc"; } 2>/dev/null || _failed=1
  { printf '%s\n' "$_now" > "$_since"; } 2>/dev/null || _failed=1
  clear_write_tracking "$_key" 2>/dev/null || true
  [ "$_failed" -eq 0 ] && [ "$_silence" -eq 0 ] && return 0
  _sentinel="$STATE/.wedge-rollback-failed-$_key"
  _sentinel_rc=0
  { printf '%s rollback-failed\n' "$_now" > "$_sentinel"; } 2>/dev/null || _sentinel_rc=$?
  [ "$_sentinel_rc" -eq 0 ] || return 2
  return 1
}

# Record an absorbed pane's periodic recheck in the fleet-wide batch. Its
# existing per-window cadence bounds logging; only the common summary cadence
# can wake for this information. A scope distinguishes changed declarations;
# min-age permits recording an elapsed declared deadline immediately.
resurface_absorbed() {  # <window> <throttle-marker> <age> <reason> [scope] [min-age]
  local win=$1 throttle=$2 age=$3 reason=$4 scope=${5-} min_age=${6:-$PAUSE_RESURFACE_SECS}
  # Keep one pending recheck per declaration; acknowledgement permits its long cadence again.
  if [ -n "$scope" ] && [ "$(cat "$throttle" 2>/dev/null || true)" = "$scope" ] \
    && fm_wake_queued_keys stale | grep -Fxq "$win"; then
    return 0
  fi
  if [ -z "$scope" ] || [ ! -e "$throttle" ] \
    || [ "$(cat "$throttle" 2>/dev/null || true)" = "$scope" ]; then
    [ "$age" -ge "$min_age" ] || return 0
    [ "$(age_of "$throttle")" -ge "$PAUSE_RESURFACE_SECS" ] || return 0   # 999999 when no prior re-surface
  fi
  watch_info_record wait "$reason"
  if [ -n "$scope" ]; then printf '%s' "$scope" > "$throttle"; else date +%s > "$throttle"; fi
}

# Defer ONE wedge escalation for a pane that went quiet while its own task
# worktree is demonstrably still being written (crew_worktree_written_since in
# fm-classify-lib.sh). The pane and the run step both say nothing is happening;
# the worktree says otherwise, and files appearing in it is the harder signal to
# fake, so the escalation is deferred rather than fired. Deliberately a DEFERRAL,
# not a cancellation: the idle timer restarts, so the next window probes again,
# and a .writing-since-<key> marker ages the whole deferral chain so the pane
# still re-surfaces once every PAUSE_RESURFACE_SECS through the shared
# resurface_absorbed above - literally the same bounded cadence a declared pause
# uses, throttled by its own .writing-resurfaced-<key> marker - and a crew whose
# worktree churns without real progress cannot stay invisible. The escalation
# counter is left alone: it is neither advanced (this is not an escalation) nor
# reset (a later genuine escalation must still carry the demand-deep-inspection
# history it had already earned).
wedge_defer_writing() {  # <window> <since-file> <triage-label> <idle-age>
  local win=$1 since_file=$2 label=$3 age=$4 key wsf wage
  key=$(window_key "$win")
  wsf="$STATE/.writing-since-$key"
  [ -e "$wsf" ] || date +%s > "$wsf"
  wage=$(age_of "$wsf")
  date +%s > "$since_file"
  resurface_absorbed "$win" "$STATE/.writing-resurfaced-$key" "$wage" \
    "stale: $win (idle ${age}s, writing its worktree for ${wage}s, rechecked on a long cadence not a wedge; confirm the writes are real progress)"
  triage_log "absorbed $label (worktree written since the idle window opened, idle ${age}s): $win"
}

# One wait record, carrying every field a recheck needs to be correct. Emitting
# them together is the point: a recheck that names the wrong human, or asks for
# an action that does not clear the lane, points the reader away from the only
# person who can end the wait, so a new kind of evidence must not be able to
# reach wedge_defer_wait without deciding all of them.
#   <kind>       what the evidence IS, as the recheck names it.
#   <subject>    WHO the wait is on, in the recheck's own words.
#   <whom>       `captain` when that subject is the captain, `supervisor` when
#                it is firstmate itself, `external` otherwise; this is what
#                applies the away-posture rule below, which only `captain` takes.
#   <action>     the one thing that clears the lane.
#   <age-record> the file whose mtime is when this wait started, or EMPTY when
#                the wait has no written record. Empty is a real answer, not a
#                degraded one: a gate the pipeline parked was never written down
#                by the worker, so there is no honest age to publish and the
#                deferral publishes none.
# The fields are joined with US (\037) rather than TAB because TAB is an IFS
# WHITESPACE character: consecutive tabs collapse under `read`, so a record with
# an empty middle field would not fail to parse, it would SHIFT every later field
# left into another field's position. US is not IFS whitespace, so consecutive
# delimiters yield genuinely empty fields and the record either parses as written
# or fails the deferral's guard.
wait_record() {  # <kind> <subject> <whom> <action> <age-record>
  printf '%s\037%s\037%s\037%s\037%s' "$1" "$2" "$3" "$4" "$5"
}

# The evidence that a quiet pane is a BOUNDED WAIT rather than a wedge suspect,
# read at the one moment it decides anything: when an escalation is about to
# fire. Two records answer it, and they are independent: the worker's own status
# line - a declared `paused:` external wait, or a verified `captain-held`
# transfer - and, when that line explains nothing, the crew's authoritative
# current state. Between them sits the backlog record of the same captain hold
# (task_captain_call_open), which a worker's line never shows once firstmate
# hands the call to the captain; it is read only here, at the threshold. That
# line predates the hold, so it is no record of when the hold began and the hold
# publishes no wait age.
#
# The generated brief promises that declaring one buys the long recheck cadence
# instead of a wedge, and the wedge timer is reachable while that declaration
# stands: a crew that declares a wait and then has an active run or busy pane
# attributed to it is handed to the timer as provably-working, and the timer then
# escalates on elapsed idle time alone. The declaration is what the worker said
# about its OWN silence, so it outranks a liveness verdict that only says
# something is running.
#
# A declared clearing time that has ALREADY passed (`paused: ... until <t>`) is
# not evidence: the wait the worker described is over, so it no longer explains
# the silence, and the pane is judged by the records below as if it had declared
# nothing - the unchanged schedule unless one of them holds. The records are read in
# this order rather than pooled because the routing already guarantees it is the
# right one: a pane whose last line is `paused:` or `captain-held:` reaches this
# timer only through pause_state_class answering `working`, so its crew state is
# a running step, never a parked gate.
#
# Where the home creates config/wedge-defer-worker-wait, the status line also
# explains the quiet when its newest event is the worker's own still-open
# `blocked:` or `needs-decision:` line (status_worker_wait_verb in
# fm-classify-lib.sh owns which lines count and what ends them). That line
# already woke firstmate, so the lane is owed firstmate's answer rather than a
# wedge alarm, and the recheck names the verb's own clearing action. Absent the
# flag no read is spent and the lane keeps the unchanged ladder.
#
# The second record is OFF unless the home creates config/wedge-defer-parked-gate,
# and that one guard is what makes an unconfigured home's behaviour identical to
# having no second record at all: it is read before the fold, so no fold or
# crew-state read is spent, no wait record exists to defer on, no recheck wording
# is reachable, and the lane keeps the unchanged escalation schedule, reason and
# demand-deep-inspection wording. Unlike the status line, which is the worker's
# own declaration about its own silence, this record is derived from a pipeline's
# gate state, so which lanes lose the ladder for it is a home's choice to make
# rather than a default every fleet inherits - the same reason
# config/turnend-churn-absorb gates its own widened absorb.
#
# The second record takes TWO signals, and needs both. The crew's authoritative
# current state must be a no-mistakes gate whose answer is owed by a HUMAN
# (crew_gate_awaits_human_decision in fm-classify-lib.sh, minted from the
# findings table's `action` column by position), AND the task's own decision fold
# must still hold an open `needs-decision` record whose key is `nm-<run>-<step>`
# for the run that verdict reports. The gate's table alone says only that the
# answer is owed by a human; the open decision bound to that run is the positive
# evidence that firstmate was actually told about THIS gate and has not answered
# yet, which is what makes the lane's quiet a wait rather than a suspected wedge.
# An open decision under any other key - an unrelated question never closed - is
# not that evidence, and neither is a verdict that names no run. The wait is owed
# by firstmate, not the captain: ask-user findings are routed to firstmate, which
# decides most of them itself, and one it escalates becomes a captain-held
# transfer that the first record above already catches. So the away-posture
# silence does not apply to it: under away posture the supervision branch is the
# actor allowed to answer it, and it is rechecked on the long cadence throughout.
# The two signals come apart in both directions, and the ladder is kept in each:
#   - the decision was ANSWERED and the crewmate has not yet relayed it with
#     `axi respond`: the gate is still reported parked and still carries the
#     ask-user row, but `fm-send --resolve-key` wrote the closing `resolved` line
#     at answer time, so the fold is empty and what is outstanding is the
#     crewmate's OWN next move;
#   - the crewmate parked at a human-owed gate and went quiet before escalating
#     it at all: nobody was ever told, so there is no wait to defer to.
# A `blocked` record does not count here: a blocker is not an unanswered gate
# decision and a different action clears it. A gate awaiting the CREWMATE's own answer is
# deliberately NOT evidence either: a crewmate that goes quiet before answering
# its own gate is exactly the wedge this ladder exists to catch, so those keep
# the unchanged schedule, reason and demand-deep-inspection wording.
# Nothing here weakens detection for a pane with no wait at all - their
# escalation schedule, reason and wording are untouched, and every way this
# signal can come back empty (an unreadable status file, a fold with nothing
# open, a key convention nobody followed) escalates on the unchanged schedule
# rather than losing the ladder. The status-line and fold reads are file reads;
# the crew-state read is the costly one (it may make a bounded no-mistakes call),
# so it is taken only behind a first fold read that finds some open
# `needs-decision` at all, and only in the at-threshold branch - at most once per
# window per STALE_ESCALATE_SECS, never on an ordinary poll.
WEDGE_BACKLOG_HOLD_KIND='captain hold'
wedge_wait_evidence() {  # <task> -> one wait_record on stdout
  local task=$1 last until statusf run verb
  [ -n "$task" ] || return 1
  statusf="$STATE/$task.status"
  status_declared_wait_line "$statusf" last
  if status_is_captain_held "$last"; then
    wait_record 'captain-held' 'awaiting the captain - verified hold transfer' \
      captain 'answer the held decision or release the hold' "$statusf"
    return 0
  fi
  if status_is_paused "$last" \
    && { ! status_paused_until "$last" until || [ "$(date +%s)" -lt "$until" ]; }; then
    wait_record 'declared wait' 'awaiting external' \
      external 'confirm the wait still holds' "$statusf"
    return 0
  fi
  if task_captain_call_open "$task"; then
    wait_record "$WEDGE_BACKLOG_HOLD_KIND" 'awaiting the captain - held in the backlog' \
      captain 'answer the held decision or release the hold' ''
    return 0
  fi
  if [ -e "$CONFIG/wedge-defer-worker-wait" ] && verb=$(status_worker_wait_verb "$statusf"); then
    if [ "$verb" = blocked ]; then
      wait_record 'declared blocker' 'awaiting firstmate - its own newest line reports a blocker' \
        supervisor 'clear the reported blocker and close it with fm-send --resolve-key' "$statusf"
    else
      wait_record 'declared decision' 'awaiting firstmate - its own newest line asks for a decision' \
        supervisor 'answer the reported decision with fm-send --resolve-key' "$statusf"
    fi
    return 0
  fi
  [ -e "$CONFIG/wedge-defer-parked-gate" ] || return 1
  if status_has_open_needs_decision "$statusf" \
    && run=$(crew_gate_awaits_human_decision "$task") \
    && status_has_open_needs_decision "$statusf" "$run"; then
    wait_record 'verified wait at a parked gate' "awaiting firstmate's ask-user decision" \
      supervisor "decide the gate's ask-user finding and relay the decision to the crewmate" ''
    return 0
  fi
  return 1
}

# Defer ONE wedge escalation for a pane whose wait record explains the quiet
# (wedge_wait_evidence above). Deliberately the same shape as
# wedge_defer_writing: a DEFERRAL, not a cancellation, so the idle timer restarts
# and the next window probes the evidence again - a wait that ends is escalating
# again within one STALE_ESCALATE_SECS, which is why the worst-case detection
# time for a pane that stops waiting does not move.
# Every word of the recheck that could be wrong per kind of evidence - the human
# it names, the action it asks for, the age it publishes - is READ FROM THE
# RECORD rather than re-derived here, so this function cannot word one kind of
# wait as another.
# A wait with a written record is aged from that file, which is when the worker
# wrote the line - anchored there rather than on a per-window marker for the same
# reason handle_paused_stale is: an idle pane churns its display (a clock, a
# token counter), and a marker this deferral kept touching would let that churn
# reset the cadence. A wait with NO written record publishes no age at all: the
# quiet window is the only clock in hand and this deferral resets it on every
# pass, so a number read from it would never grow and would tell a supervisor
# that a day-old gate opened four minutes ago. The bounded re-surface still
# fires, governed by its own throttle instead of by a wait age.
# A CAPTAIN-facing wait is not rechecked at all while the away-posture record
# exists: the one human who can answer it is away, the return brief already lists
# it, and every other captain-facing path in this file absorbs it silently for
# that reason (handle_paused_stale, surface_nonterminal_stale,
# captain_call_stale_bound). That absorb arms no throttle and, for a
# `captain-held:` line, leaves the idle timer alone: that arm of
# wedge_wait_evidence returns before any backlog, decision-fold or current-state
# read, so the only read that repeats under the away record is the one
# status-line read that predates this deferral. There is nothing costly to
# throttle there, so the recheck owed on return stays owed in full the moment the
# record is archived rather than starting a cadence nobody could act on. A
# backlog-only hold is proven by a backlog read, so its timer is restarted. The
# costly parked-gate consult is owed to the supervisor instead, never silenced
# here, and its own deferral restarts the timer below.
# The escalation counter is left alone, exactly as the write deferral leaves it:
# this is not an escalation, and a later genuine one must keep the
# demand-inspection history it had already earned.
wedge_defer_wait() {  # <window> <since-file> <triage-label> <idle-age> <wait-record>
  local win=$1 since_file=$2 label=$3 age=$4 record=$5
  local kind subject whom action anchor key mtime wage min_age waited us ok
  us=$(printf '\037')
  IFS=$us read -r kind subject whom action anchor <<EOF
$record
EOF
  # Enforce the whole of the record's own contract here, which the US delimiter
  # now makes checkable: `kind`, `subject`, `whom` and `action` are each a field
  # the recheck prints and must be non-empty, `whom` is exactly one of the three
  # values the record contract names, only `anchor` may legitimately
  # be empty, and the record holds exactly four delimiters - a surplus one is
  # visible because `read` puts everything past the last field into `anchor`.
  # A record that fails any of these is refused rather than deferred: deferring
  # is what takes the ladder away, so the unparseable case must fall back to the
  # escalation the caller was about to make.
  ok=1
  case "$whom" in
    captain|supervisor|external) ;;
    *) ok=0 ;;
  esac
  case "$anchor" in
    *"$us"*) ok=0 ;;
  esac
  if [ -z "$kind" ] || [ -z "$subject" ] || [ -z "$action" ]; then ok=0; fi
  if [ "$ok" -eq 0 ]; then
    triage_log "refused a malformed wait record for $label: $win"
    return 1
  fi
  key=$(window_key "$win")
  if [ "$whom" = captain ] && away_record_present; then
    # The backlog hold alone costs a backlog read to prove, so restart its idle
    # timer to keep that read at one per STALE_ESCALATE_SECS instead of every poll.
    [ "$kind" != "$WEDGE_BACKLOG_HOLD_KIND" ] || date +%s > "$since_file"
    triage_log "absorbed $label ($kind, never rechecked while the away-posture record exists): $win"
    return 0
  fi
  mtime=''
  [ -n "$anchor" ] && mtime=$(stat_mtime "$anchor")
  case "$mtime" in
    ''|*[!0-9]*)
      # No readable record of when the wait started - either none exists, or the
      # status file could not be read. Age from the quiet window already in hand
      # and publish nothing: anchoring on the current time instead would
      # recompute the wait age as 0 at every threshold, and the bounded
      # re-surface could then never fire at all - the one outcome this deferral
      # must not produce.
      wage=$age; min_age=0; waited=''
      ;;
    *)
      wage=$(( $(date +%s) - mtime ))
      [ "$wage" -ge 0 ] || wage=0
      min_age=$PAUSE_RESURFACE_SECS; waited=", waiting ${wage}s"
      ;;
  esac
  clear_write_tracking "$key"
  date +%s > "$since_file"
  resurface_absorbed "$win" "$STATE/.waiting-resurfaced-$key" "$wage" \
    "stale: $win (idle ${age}s${waited} - $kind, $subject, rechecked on a long cadence not a wedge; $action)" \
    '' "$min_age"
  triage_log "absorbed $label ($kind explains the quiet, idle ${age}s): $win"
  return 0
}

# Drop a window's write- and validating-deferral chains wherever its stale
# bookkeeping resets, so the bounded re-surface cadence is measured from the
# CURRENT quiet stretch and a long-finished one cannot make the next deferral
# resurface immediately. The guard-deferral run (wedge_defer_guard) ends at the
# same resets, so its cap counts only consecutive guard deferrals of one
# unbroken quiet stretch.
clear_write_tracking() {  # <window-key>
  local key=$1
  watch_remove_markers "$STATE/.writing-since-$key" "$STATE/.writing-resurfaced-$key" "$STATE/.guard-deferrals-$key" \
    "$STATE/.validating-since-$key" "$STATE/.validating-resurfaced-$key"
}

# Defer ONE wedge escalation for a pane whose crew's attributed no-mistakes run is
# running or fixing (crew_run_is_validating in fm-classify-lib.sh). The worker is
# correctly idle behind its own drive call while the pipeline executes the round,
# so the quiet pane is positive liveness rather than a wedge candidate; a parked,
# terminal, absent or unreadable run keeps the unchanged schedule.
# Deliberately the same DEFERRAL shape as wedge_defer_writing rather than a
# cancellation: the idle timer restarts, and a .validating-since-<key> marker
# holding the run id ages the chain, so a run record that keeps saying running
# with nothing executing it still re-surfaces once every PAUSE_RESURFACE_SECS
# through resurface_absorbed. A different run id starts a new chain.
# The escalation counter is left alone, as the other deferrals leave it.
# OFF unless the home creates config/wedge-defer-validating: absent the flag the
# crew state is never read here and the ladder is byte-identical.
wedge_defer_validating() {  # <window> <since-file> <triage-label> <idle-age> <task>
  local win=$1 since_file=$2 label=$3 age=$4 task=$5 verdict run step key vsf vage
  [ -e "$CONFIG/wedge-defer-validating" ] || return 1
  verdict=$(crew_run_is_validating "$task") || return 1
  run=${verdict%% *}; step=${verdict#* }
  key=$(window_key "$win")
  vsf="$STATE/.validating-since-$key"
  [ "$(cat "$vsf" 2>/dev/null || true)" = "$run" ] || printf '%s' "$run" > "$vsf"
  vage=$(age_of "$vsf")
  date +%s > "$since_file"
  resurface_absorbed "$win" "$STATE/.validating-resurfaced-$key" "$vage" \
    "stale: $win (idle ${age}s, no-mistakes run $run validating ($step) for ${vage}s, rechecked on a long cadence not a wedge; confirm the run is still progressing)"
  triage_log "absorbed $label (no-mistakes run $run validating ($step), idle ${age}s): $win"
}

# The question the wedge timer never asked before it alarmed: is there still an
# agent here to BE wedged? A wedge is something stuck that might recover, so
# re-alarming it earns its cost; an agent that is gone never moves again, its pane
# never churns, the idle timer never resets, and the escalate path below clears its
# own timer and re-arms with nothing bounding the count by default (FM_WEDGE_MAX_ESCALATIONS is the opt-in ceiling).
# docs/architecture.md owns that contract and why only these two verdicts license
# it; what the code needs stated here is the rest.
#
# fm_backend_agent_state (bin/fm-backend.sh) owns the vocabulary and the
# process-level proof behind it. Every verdict short of proof - `alive`,
# `ambiguous`, `unreadable`, `unverified`, or a read that failed outright - keeps
# the unchanged escalation schedule, reason and count, so this narrows WHICH panes
# escalate and never how loudly the ones that still do.
#
# Deliberately NOT a deferral like the two above it. They restart the idle timer
# because the pane might still be working; this is terminal for as long as the
# endpoint stays gone. The obligation deadline bounds repeat reports while the
# same endpoint remains gone. WHICH verdict fired is named for
# the same reason wedge_wait_evidence names its kind of wait: the two ask the supervisor
# for different things.
#
# The marker is owned entirely by this function and records the verdict together
# with the agent incarnation it was reported for: the task's per-incarnation busy
# gen (bin/fm-busy-lib.sh, state/<id>.busy-gen), which changes exactly when the
# agent is replaced, so a repeat is absorbed only while BOTH still match, a read
# that stops being gone still drops it, and no other reset site has to know this
# file exists. The incarnation half re-arms a relaunch: a successor's own later
# death is reported in full even when its dead display hashes identically to the
# reported one. Only when no incarnation token is readable for the task does the
# pane hash stand in as the discriminator - an unreadable token must never mean
# re-report on every threshold, so that fallback keeps today's hash-keyed absorb,
# with the residual that a record-less successor dying into a byte-identical dead
# display stays the same episode. An unchanged incarnation is absorbed between
# obligation deadlines.
# Returns 0 when it has handled the window, 1 to escalate on the unchanged path.
wedge_dead_record() {  # <window> <since-file> <triage-label> <idle-age> <pane-hash> <task> [<confirmed-state>]
  local win=$1 since_file=$2 label=$3 age=$4 hash=$5 task=$6 agent_state=${7-} key marker detail reason gen id prior=''
  key=$(window_key "$win")
  marker="$STATE/.dead-reported-$key"
  [ -n "$agent_state" ] || agent_state=$(fm_backend_agent_state "$(window_backend "$win")" "$win" 2>/dev/null) || agent_state=unreadable
  case "$agent_state" in
    dead) detail='the endpoint is still there with no agent running in it' ;;
    missing) detail='the recorded endpoint is gone' ;;
    *) rm -f "$marker"; [ -z "$task" ] || fm_obligation_clear "stale-$task"; return 1 ;;
  esac
  # Re-arm the idle timer on BOTH paths below, so the backend probe above stays on
  # its once-per-STALE_ESCALATE_SECS budget instead of running on every poll.
  date +%s > "$since_file"
  id=$hash
  if gen=$(fm_busy_current_gen "$STATE" "$task"); then
    id=$gen
  fi
  if captain_call_stale_bound "$key" "$task"; then
    [ -z "$task" ] || fm_obligation_clear "stale-$task"
    printf '%s %s' "$agent_state" "$id" > "$marker"
    return 0
  fi
  if [ -n "$task" ]; then
    [ "$(cat "$marker" 2>/dev/null || true)" != "$agent_state $id" ] || prior=$marker
    fm_obligation_observe "stale-$task" stale "$agent_state $id" "$win: $detail; reconcile this record and preserve unlanded work" "$prior" "$task" || exit 1
  fi
  if [ "$(cat "$marker" 2>/dev/null || true)" = "$agent_state $id" ]; then
    triage_log "absorbed $label (agent $agent_state, already reported once, idle ${age}s): $win"
    return 0
  fi
  reason="stale: $win (idle ${age}s, agent $agent_state - $detail, so this is not a wedge; reconcile this record, and check for unlanded work before any cleanup)"
  # Append before the marker, for the reason stale_wait_record gives: a marker
  # written ahead of a failed append outlives it, and the next sighting would then
  # absorb the retry - the one way this bound could swallow the report outright
  # rather than deliver it once.
  watch_event_append stale "$win" "$reason" || exit 1
  stale_wait_record "$key"
  printf '%s %s' "$agent_state" "$id" > "$marker"
  clear_write_tracking "$key"
  wake "$reason"
}

# Recover ordinary workers on a confirmed lost endpoint, once per incarnation.
# Reuse the secondmate attempt ledger and lock, with a separate worker namespace.
worker_dead_relaunch() {  # <task> <kind> <incarnation> <window>
  local task=$1 kind=$2 gen=$3 win=$4 last verb until attempts ledger marker prior mark out rc=0 reason
  case "$kind" in ship|scout|host) ;; *) return 1 ;; esac
  watch_task_finished "$task" && return 0
  last=$(status_current_line "$STATE/$task.status" "$kind")
  verb=$(status_line_verb "$last")
  case "$verb" in
    done|failed|needs-decision|captain-held) return 0 ;;
    paused) status_paused_until "$last" until && [ "$(date +%s)" -lt "$until" ] && return 0 ;;
  esac
  ledger="@worker-$task"; marker="$STATE/.worker-relaunch-incarnation-$task"
  fm_secondmate_liveness_lock "$ledger" || return 0
  prior=$(cat "$marker" 2>/dev/null || true)
  if [ "$prior" = "$gen" ]; then
    fm_secondmate_liveness_unlock "$ledger"; return 0
  fi
  attempts=$(fm_secondmate_liveness_recent_attempts "$ledger" 3600) || {
    fm_secondmate_liveness_unlock "$ledger"; return 1;
  }
  mark=$gen
  if [ "$attempts" -ge 2 ]; then
    if [ "$prior" = "bound:$gen" ]; then
      fm_secondmate_liveness_unlock "$ledger"; return 0
    fi
    mark="bound:$gen"
    reason="check: worker $task relanzado $attempts veces, sigue cayendo"
  else
    fm_secondmate_liveness_ledger_add "$ledger" attempt || {
      fm_secondmate_liveness_unlock "$ledger"; return 1;
    }
    out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
      bash "$SCRIPT_DIR/fm-control.sh" "$task" relaunch --if-dead \
      --note 'The previous worker exited unexpectedly. Read the task instructions, status, progress and inbox, inspect the preserved work, and continue.' 2>&1) || rc=$?
    if [ "$rc" -eq 0 ]; then
      fm_secondmate_liveness_ledger_add "$ledger" relaunched || true
      reason=''
    else
      fm_secondmate_liveness_ledger_add "$ledger" failed || true
      triage_log "worker $task auto-relaunch failed: $(fm_sm_live_first_line "$out")"
      if [ "$(fm_backend_agent_state "$(window_backend "$win")" "$win" 2>/dev/null)" = alive ]; then
        fm_secondmate_liveness_unlock "$ledger"
        return 0
      fi
      printf '%s' "$gen" > "$marker" || true
      fm_secondmate_liveness_unlock "$ledger"
      return 1
    fi
  fi
  if [ -n "$reason" ]; then
    watch_event_append check "worker-relaunch-$task" "$reason" || {
      fm_secondmate_liveness_unlock "$ledger"; return 1;
    }
  fi
  printf '%s' "$mark" > "$marker" || { fm_secondmate_liveness_unlock "$ledger"; return 1; }
  fm_secondmate_liveness_unlock "$ledger"
  [ -z "$reason" ] || wake "$reason"
  return 0
}

# A guard file is trusted only when it is a regular file, not a symlink, owned
# by the watcher's own user, and writable by nobody else, so no other account
# can choose what this watcher executes.
wedge_guard_file_trusted() {  # <path>
  local f=$1 mode
  [ -f "$f" ] && [ ! -L "$f" ] && [ -O "$f" ] || return 1
  mode=$(fm_pr_file_mode "$f") || return 1
  case "$mode" in ''|*[!0-7]*) return 1 ;; esac
  [ $(( 8#$mode & 8#022 )) -eq 0 ]
}

# Opt-in operator evidence for a pane about to wedge-escalate: the caller
# docs/jev-guards.md describes for a CRITICAL verdict. OFF unless the home
# creates config/wedge-evidence-guards, and that one existence test is what
# keeps an unconfigured home identical to having no consult at all: no guard
# runs, no record is written, and the ladder, timing and wording are unchanged.
# The file lists one absolute guard executable path per line; blank lines and
# `#` comments are skipped. The file and every listed executable must pass
# wedge_guard_file_trusted, so guard commands come only from trusted home
# config; an untrusted file or entry is skipped with a triage line.
# Each guard runs directly (no shell, no eval) as `<guard> --json`, with the
# task id and endpoint in FM_GUARD_TASK and FM_GUARD_ENDPOINT, stdin closed and
# stderr discarded, bounded by FM_WEDGE_GUARD_TIMEOUT_SECS. Its stdout must be
# exactly one JSON object whose `status` is a string and whose `recommendation`
# is a non-empty string. Only `status` CRITICAL counts; a timeout, non-zero
# exit, malformed output, OK, WARNING or UNKNOWN is no answer, and the next
# guard is asked. The first CRITICAL answer is printed as a record of the
# guard's file name and the first line of its recommendation, joined with US
# (\037) like wait_record, with control characters removed and capped at 160
# characters so it fits one wake reason. The answer is evidence only: it can defer
# one window through wedge_defer_guard and name itself in the wake, and it never
# authorizes a decision, merge, cleanup or any other action.
wedge_guard_evidence() {  # <task> <window> -> one guard record on stdout
  local task=$1 win=$2 cfg guard out verdict timeout
  cfg="$CONFIG/wedge-evidence-guards"
  [ -e "$cfg" ] || return 1
  if ! wedge_guard_file_trusted "$cfg"; then
    triage_log "refused untrusted config/wedge-evidence-guards (must be a regular file owned by this user and not group or world writable)"
    return 1
  fi
  timeout=$FM_WEDGE_GUARD_TIMEOUT_SECS
  case "$timeout" in ''|*[!0-9]*|0) timeout=5 ;; esac
  while IFS= read -r guard || [ -n "$guard" ]; do
    case "$guard" in ''|'#'*) continue ;; esac
    case "$guard" in
      /*) ;;
      *) triage_log "skipped wedge guard '$guard' (not an absolute path)"; continue ;;
    esac
    if ! wedge_guard_file_trusted "$guard" || [ ! -x "$guard" ]; then
      triage_log "skipped wedge guard $guard (not a trusted executable owned by this user)"
      continue
    fi
    out=$(fm_run_timed "$timeout" env "FM_GUARD_TASK=$task" "FM_GUARD_ENDPOINT=$win" \
      "$guard" --json </dev/null 2>/dev/null) || continue
    verdict=$(printf '%s' "$out" | jq -rs '
      if length == 1 and (.[0] | type) == "object"
         and (.[0].status | type) == "string"
         and (.[0].recommendation | type) == "string"
      then .[0].status + "\t"
           + (.[0].recommendation | split("\n")[0] | gsub("[[:cntrl:]]"; " ") | .[0:160])
      else empty end' 2>/dev/null) || continue
    case "$verdict" in
      CRITICAL$'\t'*[![:space:]]*) ;;
      *) continue ;;
    esac
    printf '%s\037%s' "${guard##*/}" "${verdict#*$'\t'}"
    return 0
  done < "$cfg"
  return 1
}

# Defer ONE wedge escalation on a guard's CRITICAL answer, the same deferral
# shape as wedge_defer_wait: the idle timer restarts so the next window asks
# again, and the escalation counter is left alone. Unlike the waits above, a
# guard is not the worker's own account of its silence, so the run of
# consecutive guard deferrals is capped at FM_WEDGE_GUARD_DEFER_MAX and counted
# in the .guard-deferrals-<key> record next to the other wedge-window records,
# never in memory, so a watcher restart keeps the count. At the cap this
# returns 1 and the caller escalates, naming the guard and its reason; that
# escalation, like every other reset of the window, ends the run
# (clear_write_tracking), so a guard that says CRITICAL forever still lets
# the lane escalate once every cap+1 windows.
wedge_defer_guard() {  # <window> <since-file> <triage-label> <idle-age> <guard-record>
  local win=$1 since_file=$2 label=$3 age=$4 record=$5 key countf n max
  key=$(window_key "$win")
  countf="$STATE/.guard-deferrals-$key"
  max=$FM_WEDGE_GUARD_DEFER_MAX
  case "$max" in ''|*[!0-9]*) max=3 ;; esac
  n=$(cat "$countf" 2>/dev/null || true)
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  [ "$n" -lt "$max" ] || return 1
  printf '%s\n' "$((n + 1))" > "$countf" || return 1
  date +%s > "$since_file"
  triage_log "absorbed $label (guard ${record%%$'\037'*} reports CRITICAL, deferral $((n + 1)) of $max, idle ${age}s): $win"
  return 0
}

# Repeat-poll wedge-timer bookkeeping for an already-classified stale hash
# absorbed as provably-working - repairs a missing/corrupt timer (self-heals a
# watcher restart between recording the hash and recording the timer), or
# escalates once STALE_ESCALATE_SECS have elapsed. Shared by both places a hash
# can be absorbed this way: the plain non-terminal path, and the
# stale_is_terminal-overridden path (a captain-relevant status-log line that an
# active run/busy pane outranked).
# The wait-evidence consult (wedge_wait_evidence), the worktree write probe, and
# the dead-record probe (wedge_dead_record) run ONLY here, inside the
# at-threshold branch that is about to escalate: on the UNCAPPED path, at most
# one each per window per STALE_ESCALATE_SECS, never on an ordinary poll,
# because the escalation that follows clears the timer they share. The
# crew-state read
# wedge_wait_evidence may take under config/wedge-defer-parked-gate keeps that
# same bound however long the wait lasts, because the deferral it feeds restarts
# the idle timer like every other deferral below; an unconfigured home never
# reaches that read at all. On the UNCAPPED path the wait consult runs first,
# because a pane that can account for its own quiet has nothing to prove through
# its worktree, and the dead-record probe runs last of the three, so the two
# cheaper deferrals keep the panes they already own on their existing bounded
# cadences and only a pane that would otherwise alarm pays for a backend read.
# Under a fired cap the dead-record probe runs first instead, because the cap
# silences escalations only and must never silence a death the operator still
# needs; the caller re-arms the shared timer on its not-dead outcome, so the
# probe keeps that same once-per-STALE_ESCALATE_SECS cadence even though no
# escalation follows here to clear it for it. The rollback-failure sentinel is
# the same contract one step earlier: it silences from the top of this function,
# where it still consults that probe before returning rather than short-circuiting
# ahead of it, and behind the same gate - nothing escalates after it either, so
# there too the probe's own re-arm of the shared idle timer is what paces it.
# The opt-in validating-run consult (wedge_defer_validating) runs after those three,
# so an endpoint with no agent left in it is still reported once even while its
# run executes; its crew-state read keeps the same one-per-threshold bound
# because its deferral restarts the idle timer. The opt-in operator guard
# consult (wedge_guard_evidence) runs after that, so a dead or missing endpoint is never deferred by a guard, and a home
# without config/wedge-evidence-guards never reaches it.
wedge_timer_check() {  # <window> <since-file> <triage-label> <escalation-count-file> <task> <pane-hash> [dialog-name] [endpoint-state]
  local win=$1 since_file=$2 label=$3 escalation_file=$4 task=$5 hash=$6 dialog=${7-} agent_state=${8-}
  local since age n prev reason evidence guard guard_note
  local _wkey _wrollback_sentinel _wrb_ts _wrb_cap_reason _wrb_cap_status _wrb_rm_status
  local _wrb_since _wrb_now _wrb_age _wrb_cap_ts _wrb_gate
  _wkey=$(window_key "$win")
  # Cap-fire short-circuit: a previous poll wrote a rollback-failure sentinel,
  # from any of the routes that have to defend cap state this state dir would not
  # persist - the cap-marker write whose own rollback also failed, the
  # escalation-count write whose failed write left the ceiling that count
  # bounds unenforceable, or the cap-fire counter reset whose failed reset
  # leaves the saturated counter standing. Within FM_ROLLBACK_SENTINEL_TTL_SECS the wedge path is silent -
  # no wake, no marker write - so the operator observes one failure per
  # wedge-event instead of a wake-queue flood under persistent fs failure.
  # Read only where the cap is configured: with FM_WEDGE_MAX_ESCALATIONS at its
  # default 0 neither this sentinel nor the cap marker below is ever written, so
  # a leftover from an earlier configured run must not keep silencing a window
  # whose operator has turned the cap back off.
  _wrollback_sentinel="$STATE/.wedge-rollback-failed-$_wkey"
  if [ "$FM_WEDGE_MAX_ESCALATIONS" -gt 0 ] && [ -e "$_wrollback_sentinel" ]; then
    _wrb_ts=$(head -1 "$_wrollback_sentinel" 2>/dev/null | awk '{print $1}')
    _wedge_cap_int _wrb_ts "$_wrb_ts" 0 0
    fm_epoch_seconds_to _wrb_now
    if [ "$_wrb_ts" -ne 0 ] && [ $(( _wrb_now - _wrb_ts )) -lt "$FM_ROLLBACK_SENTINEL_TTL_SECS" ]; then
      # The poll already checked endpoint loss before pane capture. Use that
      # result at the ladder's normal deadline and re-arm the timer even when
      # the record is live. A missing timer is repaired at the first check.
      _wrb_gate=1
      _wrb_age=0
      _wrb_since=$(cat "$since_file" 2>/dev/null || true)
      case "$_wrb_since" in
        ''|*[!0-9]*)
          clear_write_tracking "$_wkey"
          { printf '%s\n' "$_wrb_now" > "$since_file"; } 2>/dev/null || true
          ;;
        *)
          _wrb_age=$(( _wrb_now - _wrb_since ))
          [ "$_wrb_age" -ge "$STALE_ESCALATE_SECS" ] || _wrb_gate=0
          ;;
      esac
      if [ "$_wrb_gate" -eq 1 ]; then
        triage_log "wedge_timer_check: rollback-failed sentinel active for $win (TTL $FM_ROLLBACK_SENTINEL_TTL_SECS); escalations silenced to prevent queue-flood under persistent fs failure; operator can rm the sentinel for immediate re-engagement"
        wedge_dead_record "$win" "$since_file" "$label" "$_wrb_age" "$hash" "$task" "$agent_state" \
          || { fm_epoch_seconds_to _wrb_now; printf '%s\n' "$_wrb_now" > "$since_file"; }
      fi
      return 0
    fi
    rm -f "$_wrollback_sentinel"
  fi
  since=$(cat "$since_file" 2>/dev/null || true)
  case "$since" in
    ''|*[!0-9]*)
      # Publish the repaired timer only after its old deferral chains are
      # gone, so observers cannot mistake a new idle window for the old chain.
      clear_write_tracking "$_wkey"
      date +%s > "$since_file"
      triage_log "absorbed $label timer reset: $win"
      ;;
    *)
      fm_epoch_seconds_to age
      age=$(( age - since ))
      if [ "$age" -ge "$STALE_ESCALATE_SECS" ]; then
        # The cap marker a fired cap wrote for this WINDOW silences further
        # wedge escalations within FM_CAP_HORIZON_SECS, so a hash-churning busy
        # pane cannot rebuild the escalation counter on a fresh hash and re-fire
        # PERMANENTLY-WEDGED every FM_WEDGE_MAX_ESCALATIONS polls. Honored until
        # the horizon elapses; after that the marker is stale and a new wedge
        # re-fires.
        # Reuse the poll's endpoint observation. A live observation re-arms
        # the idle timer without advancing the capped ladder.
        # Every deferral and the cap fire itself stay behind this check, so no
        # re-surface wake or duplicate terminal row can slip through the cap.
        # The marker is read only where the cap is configured, so a leftover from
        # an earlier configured run cannot silence a window once the cap is off.
        if [ "$FM_WEDGE_MAX_ESCALATIONS" -gt 0 ] && _wedge_cap_marker_stands "$_wkey"; then
          wedge_dead_record "$win" "$since_file" "$label" "$age" "$hash" "$task" "$agent_state" \
            || { fm_epoch_seconds_to _wrb_now; printf '%s\n' "$_wrb_now" > "$since_file"; }
          return 0
        fi
        if evidence=$(wedge_wait_evidence "$task") &&
           wedge_defer_wait "$win" "$since_file" "$label" "$age" "$evidence"; then
          return 0
        fi
        if crew_worktree_written_since "$task" "$STATE" "$since_file"; then
          wedge_defer_writing "$win" "$since_file" "$label" "$age"
          return 0
        fi
        if wedge_dead_record "$win" "$since_file" "$label" "$age" "$hash" "$task" "$agent_state"; then
          return 0
        fi
        # Check actual endpoint loss first. Only a due timer needs to
        # consult the worker record or a fresh observation of a wait.
        if [ -z "$dialog" ] && fm_wake_quiet_pane "$win" wedge; then
          date +%s > "$since_file"
          return 0
        fi
        if wedge_defer_validating "$win" "$since_file" "$label" "$age" "$task"; then
          return 0
        fi
        guard_note=''
        if guard=$(wedge_guard_evidence "$task" "$win"); then
          if wedge_defer_guard "$win" "$since_file" "$label" "$age" "$guard"; then
            return 0
          fi
          guard_note="; guard ${guard%%$'\037'*} still reports CRITICAL (${guard#*$'\037'}) after its consecutive-deferral cap, so recheck the lane"
        fi
        # The count is cap state - the only state the ceiling below is computed
        # from - so whatever the counter file holds is validated to a count here,
        # like every other marker this ladder reads, rather than reaching the
        # arithmetic as whatever bytes a partial write left in it.
        prev=$(cat "$escalation_file" 2>/dev/null || true)
        _wedge_cap_int prev "$prev" 0 0
        n=$(( prev + 1 ))
        # Brace-wrapped so a failed redirect's own diagnostic is captured by the
        # wrapper's stderr rather than leaking past it. With the cap OFF there
        # is no ceiling to enforce, so the count stays a reporting aid and the
        # failure is logged alone: the next poll restarts this window's count at
        # 1, which is the schedule an unconfigured home has always had.
        # With the cap ON that same failure is fatal to the ceiling rather than
        # to the watcher: the count the cap would have stopped at was never
        # recorded, so every later poll reads 1 again and republishes an
        # escalation - the unbounded train this cap exists to bound, with only a
        # triage line, in a log documented as safe to delete, to show for it. So
        # it takes the same three-tier defence the cap-marker write below takes,
        # ending the cycle before an escalation whose count is unrecorded can be
        # published: roll the wedge state back, silence the path through the
        # rollback-failure sentinel whatever that rollback managed to do, and end
        # the cycle only when even the sentinel cannot be written. An operator
        # can rm that sentinel to re-engage at once, exactly as on that route.
        _wrb_cap_status=0
        { echo "$n" > "$escalation_file"; } 2>/dev/null || _wrb_cap_status=1
        if [ "$_wrb_cap_status" -ne 0 ]; then
          if [ "$FM_WEDGE_MAX_ESCALATIONS" -eq 0 ]; then
            triage_log "wedge_timer_check: escalation counter write FAILED for $win ($escalation_file); the next poll restarts this window's count at 1"
          else
            _wrb_rm_status=0
            _wedge_cap_rollback "$_wkey" "$escalation_file" "$since_file" 1 || _wrb_rm_status=$?
            if [ "$_wrb_rm_status" -eq 2 ]; then
              triage_log "wedge escalation counter write FAILED AND rollback AND sentinel write ALL FAILED on $win - the cap cannot be enforced and nothing could silence the wedge path; operator MUST intervene"
              exit 1
            fi
            triage_log "wedge escalation counter write FAILED on $win - cap state rolled back and the wedge path silenced (TTL $FM_ROLLBACK_SENTINEL_TTL_SECS), since a ceiling whose count cannot be recorded cannot stop the next poll's escalation; operator can rm the sentinel for immediate re-engagement"
            exit 1
          fi
        fi
        reason="stale: $win (idle ${age}s, possible wedge, escalation $n$guard_note)"
        if [ "$n" -ge "$FM_WEDGE_DEMAND_INSPECT_COUNT" ]; then
          reason="stale: $win (idle ${age}s, possible wedge, escalation $n, demand-deep-inspection: same pane has wedge-escalated $n times in a row - do not re-absorb on the run-step/pane state alone$guard_note)"
        fi
        # Cap-fire block: when FM_WEDGE_MAX_ESCALATIONS is configured above 0
        # and the per-window escalation counter has reached the bound, emit
        # ONE terminal wake (PERMANENTLY-WEDGED) and write the WINDOW-scoped
        # cap marker so subsequent polls for this window short-circuit on the
        # marker check whatever hash they render. The terminal wake carries the
        # same evidence the escalation it replaces would have carried, because
        # it is the only one this window publishes for the rest of the horizon.
        # Every cap-state write on this route - the escalation count above, the
        # cap marker, and the escalation-counter reset the fire ends its episode
        # with - takes that one three-tier defence, so a state dir that refuses
        # any of them is never walked past with cap state it did not take: roll
        # the cap state back rather than amplify a single write failure into a
        # queue flood, and where the rollback itself fails write a transient
        # sentinel so the next polls stay silent for FM_ROLLBACK_SENTINEL_TTL_SECS.
        if [ "$FM_WEDGE_MAX_ESCALATIONS" -gt 0 ] && [ "$n" -ge "$FM_WEDGE_MAX_ESCALATIONS" ]; then
          _wrb_cap_reason="$reason, PERMANENTLY-WEDGED: FM_WEDGE_MAX_ESCALATIONS=$FM_WEDGE_MAX_ESCALATIONS reached - no further wedge escalations for this WINDOW while its cap marker stands: until FM_CAP_HORIZON_SECS elapses, the crew resumes, or the operator manually removes STATE/.wedge-permanent-<key>"
          _wrb_cap_reason=$(stale_reason_naming_dialog "$_wrb_cap_reason" "$dialog")
          _wrb_cap_status=0
          _wedge_cap_terminal_append "$win" "$_wkey" "$_wrb_cap_reason" || _wrb_cap_status=$?
          if [ "$_wrb_cap_status" -eq 3 ]; then
            triage_log "wedge cap for $win already has an unacknowledged PERMANENTLY-WEDGED wake queued; suppressing the duplicate terminal wake"
          elif [ "$_wrb_cap_status" -eq 4 ]; then
            triage_log "wedge cap could not hold the wake-queue append lock for $win, no cap marker written (next poll will retry)"
            exit 1
          elif [ "$_wrb_cap_status" -ne 0 ]; then
            triage_log "wedge watch_event_append FAILED for cap on $win, no cap marker written (next poll will retry)"
            exit 1
          fi
          fm_epoch_seconds_to _wrb_cap_ts
          if ! { printf '%s\n' "$_wrb_cap_ts" > "$STATE/.wedge-permanent-$_wkey"; } 2>/dev/null; then
            _wrb_rm_status=0
            _wedge_cap_rollback "$_wkey" "$escalation_file" "$since_file" || _wrb_rm_status=$?
            case "$_wrb_rm_status" in
              2) triage_log "wedge cap-marker write FAILED AND rollback AND sentinel write ALL FAILED on $win - no queue-flood suppression; operator MUST intervene"; exit 1 ;;
              1) triage_log "wedge cap-marker write FAILED AND rollback ALSO FAILED on $win - sentinel set (TTL $FM_ROLLBACK_SENTINEL_TTL_SECS); no wake-amplification"; exit 1 ;;
              *) triage_log "wedge cap-marker write FAILED on $win - cap state rolled back"; exit 1 ;;
            esac
          fi
          wedge_episode_end "$_wkey" 1
          clear_write_tracking "$_wkey"
          # The reset is cap state like the count write above it, and the one
          # whose failure the horizon would otherwise hide: it is what lets the
          # count climb a fresh 1..N once the cap marker expires, so a state dir
          # that refuses it leaves the counter saturated at the bound and the
          # first post-horizon threshold would re-fire this terminal silence
          # instead of escalating. The cycle ends in every failure tier, so the
          # capped wake never goes out inline off a reset that failed; the durable
          # terminal row this fire already queued stands for the drain.
          if ! { : > "$escalation_file"; } 2>/dev/null; then
            _wrb_rm_status=0
            _wedge_cap_rollback "$_wkey" "$escalation_file" "$since_file" || _wrb_rm_status=$?
            case "$_wrb_rm_status" in
              2) triage_log "wedge escalation-counter reset FAILED AND rollback AND sentinel write ALL FAILED on $win - the counter stays saturated once the marker's horizon elapses; operator MUST intervene"; exit 1 ;;
              1) triage_log "wedge escalation-counter reset FAILED AND rollback ALSO FAILED on $win - sentinel set (TTL $FM_ROLLBACK_SENTINEL_TTL_SECS); no wake-amplification"; exit 1 ;;
              *) triage_log "wedge escalation-counter reset FAILED on $win - escalation count rolled back; the cap marker stands, so this window stays silent until its horizon (FM_CAP_HORIZON_SECS) elapses or an episode-ending route releases it (an operator can delete the marker to re-engage at once)"; exit 1 ;;
            esac
          fi
          triage_log "wedge permanently capped: $win (escalation $n, max $FM_WEDGE_MAX_ESCALATIONS, hash ${hash:0:12})"
          [ "$_wrb_cap_status" -eq 3 ] || wake "$_wrb_cap_reason"
          return 0
        fi
        reason=$(stale_reason_naming_dialog "$reason" "$dialog")
        watch_event_append check "$win" "$reason" || exit 1
        # The ladder's own step, not an episode end: this pane is still wedged,
        # so the idle timer restarts for the next rung of the same escalation
        # count and the cap that fired stays exactly where it is.
        rm -f "$since_file"
        clear_write_tracking "$_wkey"
        wake "$reason"
      fi
      ;;
  esac
}

# busy_turn_over_age: 0 iff the last completed turn, explicit native-harness
# progress and the live session transcript are all at least BUSY_TURN_MAX_SECS old. Progress is actual observed model
# or tool activity, never a timer or a busy footer. It does not emit a wake or
# change semantic busy state. Before either marker exists, age the spawn record.
# The caller checks busy state and routes a crossed bound through inspection.
busy_turn_over_age() {  # <task>
  local task=$1 f progress transcript
  f="$STATE/$task.turn-ended"
  [ -e "$f" ] || f="$STATE/$task.meta"
  progress="$STATE/$task.progress"
  if [ -f "$progress" ] && [ "$progress" -nt "$f" ]; then f="$progress"; fi
  [ "$(age_of "$f")" -ge "$BUSY_TURN_MAX_SECS" ] || return 1
  # The harness appends every model call and tool result to the live session
  # transcript. Codex reports only completed turns, so on 9 Dec a remote host
  # scout working one long turn woke its primary 49 times as a possible wedge.
  transcript=$(busy_turn_transcript "$task") && [ "$transcript" -nt "$f" ] || return 0
  [ "$(age_of "$transcript")" -ge "$BUSY_TURN_MAX_SECS" ]
}

# The task's active session transcript, from its sessions record.
busy_turn_transcript() {  # <task>
  local sessions path
  sessions=$(fm_meta_get "$STATE/$1.meta" sessions_file) || return 1
  [ -f "$sessions" ] || return 1
  path=$(grep '"status": *"active"' "$sessions" | tail -1 | sed -n 's/.*"session": *"\([^"]*\)".*/\1/p')
  [ -n "$path" ] && [ -f "$path" ] || return 1
  printf '%s\n' "$path"
}

# A declared dependency explains waiting in every harness and posture. Keep its
# existing per-declaration logging cadence; only the fleet-wide batch may wake.
# Timed resumption belongs to paused_until_resume, not to a model reminder.
handle_paused_stale() {  # <window> <task> <hash>
  local win=$1 task=$2 h=$3 key age declaration last until since evidence
  window_key "$win" key
  printf '%s' "$h" > "$STATE/.stale-$key"
  : > "$STATE/.paused-$key"
  clear_write_tracking "$key"
  age=$(age_of "$STATE/$task.status")
  status_declared_wait_line "$STATE/$task.status" last
  # A verified backlog hold explains the wait after the worker's deadline.
  # Reuse the ladder's hold cadence and away policy.
  if status_is_paused "$last" && status_paused_until "$last" until \
    && [ "$(fm_platform_epoch)" -ge "$until" ] && pause_backlog_hold "$task"; then
    since="$STATE/.stale-since-$key"
    [ "$(age_of "$since")" -ge "$STALE_ESCALATE_SECS" ] || return 0
    if evidence=$(wedge_wait_evidence "$task"); then
      wedge_episode_end "$key"
      wedge_defer_wait "$win" "$since" 'expired pause' "$age" "$evidence" && return 0
    fi
  fi
  wedge_episode_end "$key"
  if captain_held_silenced "$last"; then
    triage_log "absorbed declared wait (captain-held, never rechecked while the away-posture record exists): $win"
    return 0
  fi
  declaration="declared:$(fm_wake_signal_sig "$STATE/$task.status" || true)"
  resurface_absorbed "$win" "$STATE/.paused-resurfaced-$key" "$age" \
    "declared wait: $win; $last" "$declaration"
}

# A busy pane's declared dependency is the same informational wait as an idle
# pane's. Undeclared work retains the existing wedge/recovery path.
busy_turn_bound_check() {  # <window> <task> <hash> <since-file> <escalation-file> [dialog-name] [endpoint-state]
  local win=$1 task=$2 h=$3 since_file=$4 escalation_file=$5 dialog=${6-} agent_state=${7-} key last
  status_declared_wait_line "$STATE/$task.status" last
  if status_is_paused_or_captain_held "$last"; then
    handle_paused_stale "$win" "$task" "$h"
    return 0
  fi
  if watch_task_finished "$task"; then
    key=$(window_key "$win")
    wedge_episode_end "$key"
    clear_write_tracking "$key"
    return 1
  fi
  wedge_timer_check "$win" "$since_file" "busy (no completed turn)" "$escalation_file" "$task" "$h" "$dialog" "$agent_state"
  return 1
}

clear_pause_state() {  # <window-key>
  local key=$1
  rm -f "$STATE/.paused-$key" "$STATE/.paused-rechecked-$key" "$STATE/.paused-resurfaced-$key"
}

# The hash-scoped half of clear_pause_tracking: the stale suppressor, its wedge
# timer, escalation count, and any cap markers that episode fired, and both
# deferral chains the timer can take - the write- and validating-deferral
# chains and the wait-deferral throttle.
# Split out so a caller
# that must keep a window's DECLARATION-scoped pause state - its .paused-* flag,
# recheck, and re-surface throttle - can still reset the per-hash half alone.
clear_stale_hash_tracking() {  # <window-key>
  local key=$1
  clear_write_tracking "$key"
  wedge_episode_end "$key"
  rm -f "$STATE/.stale-$key" \
    "$STATE/.waiting-resurfaced-$key"
}

# The away daemon copies a dialog name off a self-handled stale wake into this
# file, keyed the same way as its persistence marker. A later poll that does
# not show the picker removes it, so a closed picker is not named on the wedge
# that marker still ages toward. The test for the file runs first and forks
# nothing when there is none.
clear_dialog_suffix() {  # <task>
  local key=${1-}
  [ -n "$key" ] || return 0
  key=${key//:/_}
  key=${key//\//_}
  key=${key//./_}
  [ -e "$STATE/.subsuper-dialog-$key" ] || return 0
  rm -f "$STATE/.subsuper-dialog-$key"
}

# Name a blocking dialog on a plain stale reason or the final wedge escalation,
# the only two reasons that carry it. The name stays inside the one
# parenthetical, after every clause already there, because the away daemon
# matches "idle *s, possible wedge, escalation *" as a prefix. A reason with no
# parenthetical gains one.
stale_reason_naming_dialog() {  # <reason> [dialog-name]
  local reason=$1 name=${2-}
  [ -n "$name" ] || { printf '%s' "$reason"; return 0; }
  case "$reason" in
    *\)) printf '%s' "${reason%)}" ", blocked-on-prompt: $name)" ;;
    *) printf '%s' "$reason (blocked-on-prompt: $name)" ;;
  esac
}

clear_pause_tracking() {  # <window-key>
  local key=$1
  clear_pause_state "$key"
  clear_stale_hash_tracking "$key"
}

# Reconcile a declared pause or captain-held status with authoritative crew state.
# After fm-crew-state has fallen back to stopped or unknown, paused classification is
# recovered only for a confidently dead ordinary crew, or for a secondmate, whose
# endpoint liveness this function deliberately never reads.
pause_state_class() {  # <window> <task>
  local win=$1 task=$2 key last recheck_file class agent_alive kind
  window_key "$win" key
  status_declared_wait_line "$STATE/$task.status" last
  recheck_file="$STATE/.paused-rechecked-$key"
  if ! status_is_paused_or_captain_held "$last"; then
    rm -f "$recheck_file"
    crew_absorb_class "$task"
    return
  fi
  # Read once past the declared-wait gate and reused by both liveness gates below,
  # so a mate's stale poll costs one metadata scan rather than one per gate, and the
  # far more common no-declaration path above still costs none.
  kind=$(window_kind "$win")
  if [ -e "$STATE/.paused-$key" ] && [ "$(age_of "$recheck_file")" -lt "$STALE_ESCALATE_SECS" ]; then
    if [ "$kind" != secondmate ]; then
      agent_alive=$(fm_backend_agent_alive "$(window_backend "$win")" "$win" 2>/dev/null) || agent_alive=unknown
      if [ "$agent_alive" != dead ]; then
        rm -f "$recheck_file"
        printf 'none'
        return
      fi
    fi
    printf 'paused'
    return
  fi
  class=$(crew_absorb_class "$task")
  if [ "$class" = working ]; then
    rm -f "$recheck_file"
    printf 'working'
    return
  fi
  if [ "$kind" != secondmate ]; then
    agent_alive=$(fm_backend_agent_alive "$(window_backend "$win")" "$win" 2>/dev/null) || agent_alive=unknown
    if [ "$agent_alive" != dead ]; then
      rm -f "$recheck_file"
      printf 'none'
      return
    fi
  fi
  # Recover paused classification for a declared wait that authoritative crew state
  # could not name. Reaching here already proves the only two admissible cases: an
  # ordinary crew whose agent the gate above confirmed dead, so no live decision gate
  # is being silenced, or a secondmate, whose endpoint liveness is deliberately never
  # read and so cannot supply that confirmation. Without the mate case a mate's
  # status-declared `captain-held` transfer - which has no current-state mapping
  # and so arrives as `none` - would be silenced by every caller rather than taking
  # the bounded re-surface cadence, and a forgotten declaration would rot invisibly.
  [ "$class" = none ] && class=paused
  case "$class" in
    paused) date +%s > "$recheck_file" ;;
    *) rm -f "$recheck_file" ;;
  esac
  printf '%s' "$class"
}

# The two records of one ordinary crew wait, and why its stale alarm reads both.
#
# status_is_paused_or_captain_held reads the status LINE a worker wrote, which is
# the only record when the worker itself is waiting. It is not the only record
# there is: once firstmate hands work to the captain, the wait is written into the
# BACKLOG by bin/fm-captain-hold.sh, and the worker's last line stays whatever it
# was - routinely `done` after a PR delivery, which no line predicate can
# read as a wait. An alarm bounded only by the line therefore re-fires for the
# captain's whole thinking time, on exactly the work they already have in hand.
#
# `open` is that record's own read-only predicate and owns its semantics: exit 0
# still an open captain call, 1 not, 2 could not be established. Only a 0 bounds
# an alarm here, so an unreadable backlog, an incompatible or absent tasks-axi,
# and a row this home does not carry all keep alarming exactly as they do today -
# a wait this watcher cannot prove is not a wait.
#
# The read costs one subprocess and runs only where the watcher is about to
# alarm, so at most once per distinct stale hash per window, or once per
# STALE_ESCALATE_SECS at the wedge threshold (wedge_wait_evidence), beside the
# crew-state read the same paths already pay. The secondmate stale gate deliberately runs
# before this bound and admits only status-declared waits: a backlog-only hold
# whose mate still says `working:` or `done:` does not reach this read. Reaching
# it would put backlog reads into windows deliberately skipped on ordinary polls.
STALE_WAIT_DECLARATION=

CAPTAIN_CALL_IDENTITY=

# Whether this poll's hold scan proves that a task has no open captain call.
# Asking fm-captain-hold.sh costs a process and two backlog reads per task, so
# only a task the scan lists as captain-held, or any task when the scan is
# unavailable, asks it.
captain_call_absent_by_scan() {  # <task>
  pause_backlog_hold "$1" >/dev/null 2>&1
  [ "${PAUSE_HOLD_SCAN:-}" = ready ] && [ "$CAPTAIN_HOLD_IDS" != '?' ] || return 1
  case " $CAPTAIN_HOLD_IDS " in *" $1 "*) return 1 ;; esac
}

task_captain_call_open() {  # <task>
  local task=$1
  CAPTAIN_CALL_IDENTITY=
  [ -n "$task" ] || return 1
  ! captain_call_absent_by_scan "$task" || return 1
  CAPTAIN_CALL_IDENTITY=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-captain-hold.sh" \
    open "$task" --identity 2>/dev/null) || return 1
  return 0
}

# The identity a re-surface throttle is bound to: the task's whole status-log
# signature. Any new status event - a replacement wait, a fresh delivery, a
# blocker - changes it and so starts its own window instead of inheriting the
# silence of the one before it.
stale_wait_declaration() {  # <task>
  printf 'declared:%s' "$(fm_wake_signal_sig "$STATE/$1.status" || true)"
}

# The same scope for a captain call, carrying the CALL's own lifecycle identity
# beside the status signature. The status log is not enough on its own: a task
# can be answered with `--release` and held again as a genuinely different call
# without any status append, and binding the throttle to the signature alone let
# the second call inherit the first one's silence and absorbed its first sight.
# That first sight is the one alarm this bound must never swallow - a decision
# waiting on the captain that is never surfaced is invisible, where a delivery
# announced twice is merely noise.
captain_call_declaration() {  # <task> <call-identity>
  printf 'captain-hold:%s:%s' "$2" "$(fm_wake_signal_sig "$STATE/$1.status" || true)"
}

# 0 when <declaration> has already been alarmed for this window inside the
# current PAUSE_RESURFACE_SECS. A pure read: recording an alarm is the caller's,
# so the throttle is never advanced by a sighting it just absorbed.
stale_wait_throttled() {  # <window-key> <declaration>
  local throttle="$STATE/.paused-resurfaced-$1"
  [ "$(cat "$throttle" 2>/dev/null || true)" = "$2" ] \
    && [ "$(age_of "$throttle")" -lt "$PAUSE_RESURFACE_SECS" ]
}

# The same bound, for a stale window whose last line IS captain-relevant. That
# line is real and its first sight must still reach the captain, but a delivery
# they are already holding has nothing new to say on the next pane tick.
# Sets STALE_WAIT_DECLARATION to the scope this sighting is bound to, and leaves
# it EMPTY when no open captain call bounds it, so an unheld delivery, a blocker,
# and a failure alarm exactly as they do today.
# Returns 0 to absorb this sighting; 1 to alarm, after which the caller records
# the throttle through stale_wait_record once its own wake append has succeeded.
# Record a fired wake against the bounded cadence, and ONLY after that wake was
# durably appended. A marker written ahead of the append outlives a failed one:
# the watcher exits with no wake queued, and the next sighting reads the fresh
# marker and absorbs the retry, which is the single way this bound could swallow
# an alarm outright rather than delay it.
stale_wait_record() {  # <window-key>
  [ -n "$STALE_WAIT_DECLARATION" ] || return 0
  printf '%s' "$STALE_WAIT_DECLARATION" > "$STATE/.paused-resurfaced-$1"
}

# Bound a due stale alarm for an ordinary crew task held for the captain.
# Backlog-only secondmate holds are outside this guard because the earlier gate
# preserves their no-backlog-read hot path.
# While the away-posture record exists the bound is absolute: an open captain
# call is never rechecked, whatever the throttle says, because nobody is there
# to answer it and the return brief lists it.
captain_call_stale_bound() {  # <window-key> <task>
  local key=$1 task=$2
  STALE_WAIT_DECLARATION=
  # An open decision already has its signal wake; pane churn adds no work
  # while authoritative state still confirms the wait.
  if status_has_open_needs_decision "$STATE/$task.status"; then
    case "$("$FM_CREW_STATE_BIN" "$task" 2>/dev/null)" in
      'state: parked '*)
        STALE_WAIT_DECLARATION=$(stale_wait_declaration "$task")
        return 0 ;;
    esac
  fi
  task_captain_call_open "$task" || return 1
  STALE_WAIT_DECLARATION=$(captain_call_declaration "$task" "$CAPTAIN_CALL_IDENTITY")
  away_record_present && return 0
  stale_wait_throttled "$key" "$STALE_WAIT_DECLARATION"
}

# One actionable row per completed worker turn and task revision. Screen redraws
# and wedge timers cannot renew it. An unacknowledged row remains in the normal
# queue for the primary and its successor.
# Asked for queued rows on every poll. A live pid keeps its ancestry, so the
# answer is kept for the lock owner seen last.
CODEX_PRIMARY_OWNER_PID='' CODEX_PRIMARY_OWNER_RC=1
codex_primary_owner() {
  local owner
  [ -r "$STATE/.lock" ] && read -r owner < "$STATE/.lock" && [[ $owner =~ ^[1-9][0-9]*$ ]] || return 1
  if [ "$owner" != "$CODEX_PRIMARY_OWNER_PID" ]; then
    CODEX_PRIMARY_OWNER_RC=1
    [[ $("$SCRIPT_DIR/fm-harness.sh" ancestry "$owner" 2>/dev/null) == *' codex' ]] && CODEX_PRIMARY_OWNER_RC=0
    CODEX_PRIMARY_OWNER_PID=$owner
  fi
  return "$CODEX_PRIMARY_OWNER_RC"
}

codex_idle_review() {  # <task> <window>
  local task=$1 win=$2 revision marker="$STATE/.idle-reviewed-$1" reason
  [ "$(fm_meta_get "$STATE/$task.meta" harness)" = codex ] || return 1
  [ "$(status_line_verb "$(status_last_phase_line "$STATE/$task.status")")" = working ] || return 1
  [ -d "$STATE/$task.inbox" ] && [ -r "$STATE/$task.inbox" ] && [ -x "$STATE/$task.inbox" ] || return 1
  compgen -G "$STATE/$task.inbox/*.msg" >/dev/null && return 1
  codex_primary_owner || return 1
  crew_is_provably_working "$task" && return 1
  revision=$(python3 "$SCRIPT_DIR/fm-worker-message.py" idle-revision "$STATE" "$task") || return 1
  [ "$(cat "$marker" 2>/dev/null)" != "$revision" ] || return 0
  reason="check: completed worker turn awaiting review: $task ($win) revision=$revision"
  fm_wake_append check "idle-review:$task" "$reason" || exit 1
  fm_primary_wake_record "$marker" "$revision" || exit 1
  wake "$reason"
  return 0
}

# Surface a stale pane no classifier could resolve, so firstmate inspects it: it
# may have finished through an interactive menu that wrote no status, be waiting on
# a decision, or be wedged. pause_state_class deliberately answers `none` for a
# still-LIVE agent even under a declared wait, so a worker genuinely waiting on a
# decision is never silenced - which routes every parked-but-live worker here, on
# first sight of each distinct stale hash.
#
# So a legitimate wait bounds this path to the same once-per-PAUSE_RESURFACE_SECS
# cadence resurface_absorbed owns for the absorbed paths, throttled by this
# window's own .paused-resurfaced-<key> marker: an idle parked pane still churns
# its hash (a clock, a token counter), and each new hash re-enters this path, so
# without that bound one wait re-alarms firstmate for its whole duration.
# The FIRST sight still wakes, keeping the inspect-an-inconclusive-state intent,
# and the throttle is read BEFORE anything is queued and advanced only by a wake
# that really fires - a throttle written by the wake it should have prevented, or
# read after that wake was already appended, bounds nothing.
# Both records of an ordinary crew wait bound it (see task_captain_call_open
# above): the status line the worker declared, and the backlog hold firstmate
# recorded once the captain took the work in hand.
surface_nonterminal_stale() {  # <window> <hash> [dialog-name]
  local win=$1 h=$2 dialog=${3-} key task last declared=1 bounded=1 throttled=1 until now reason=''
  window_key "$win" key
  task=$(window_to_task "$win" "$STATE")
  status_declared_wait_line "$STATE/$task.status" last
  STALE_WAIT_DECLARATION=
  if status_is_paused "$last"; then
    declared=0
    bounded=0
    STALE_WAIT_DECLARATION=$(stale_wait_declaration "$task")
    if status_paused_until "$last" until; then
      now=$(date +%s)
      if [ "$now" -lt "$until" ]; then
        throttled=0
      else
        STALE_WAIT_DECLARATION="$STALE_WAIT_DECLARATION:due"
        stale_wait_throttled "$key" "$STALE_WAIT_DECLARATION" && throttled=0
      fi
    else
      stale_wait_throttled "$key" "$STALE_WAIT_DECLARATION" && throttled=0
    fi
  elif status_is_captain_held "$last"; then
    declared=0
    bounded=0
    STALE_WAIT_DECLARATION=$(stale_wait_declaration "$task")
    if captain_held_silenced "$last"; then
      throttled=0
    else
      stale_wait_throttled "$key" "$STALE_WAIT_DECLARATION" && throttled=0
    fi
  elif captain_call_stale_bound "$key" "$task"; then
    bounded=0
    throttled=0
  elif [ -z "$STALE_WAIT_DECLARATION" ] && unknown_alive_stale_bound "$win" "$task"; then
    bounded=0
    throttled=0
  elif [ -n "$STALE_WAIT_DECLARATION" ]; then
    bounded=0
  fi
  if [ "$throttled" -ne 0 ]; then
    reason=$(stale_reason_naming_dialog "stale: $win" "$dialog")
    if [ -n "$dialog" ]; then
      watch_event_append check "native-transition:$win" "$reason" || exit 1
    else
      watch_event_append stale "$win" "$reason" || exit 1
    fi
    stale_wait_record "$key"
  fi
  printf '%s' "$h" > "$STATE/.stale-$key"
  # First-sight surface: the pre-cap watcher kept the escalation counter here,
  # so the count resets only under a configured cap (keep-count contract).
  wedge_episode_end "$key" 0 1
  clear_write_tracking "$key"
  if [ "$declared" -eq 0 ]; then
    : > "$STATE/.paused-$key"
    date +%s > "$STATE/.paused-rechecked-$key"
  elif [ "$bounded" -eq 0 ]; then
    # A backlog hold is NOT a declared pause, and must not be dressed up as one:
    # the loop-top reconciliation and pause_state_class both read the status LINE,
    # so a .paused-* flag this line does not support would be cleared on the next
    # poll - taking the throttle with it - and would hand the mate and dead-agent
    # cadences a declaration they were never given. Only the shared re-surface
    # marker is kept, which is the whole of what this bound needs.
    rm -f "$STATE/.paused-$key" "$STATE/.paused-rechecked-$key"
  else
    clear_pause_state "$key"
  fi
  if [ "$throttled" -eq 0 ]; then
    triage_log "absorbed non-terminal stale (declared wait or open captain call already re-surfaced this window): $win"
    return 0
  fi
  wake "$reason"
}

# Bound repeat first-sight alarms only when the semantic busy reader cannot
# classify the pane, the recovery-grade endpoint probe confirms its agent is
# still alive, AND the pane shows progress evidence inside one
# STALE_ESCALATE_SECS window: its own status log written within it, or its own
# task worktree written within it (crew_worktree_written_since, the same probe,
# prune list and depth the wedge timer's write deferral uses). An unknown-but-
# alive pane with neither keeps surfacing on every new hash exactly as any
# not-provably-working stale does, so a wedged pane that still animates is never
# silenced by liveness alone. The first inconclusive sight remains actionable.
# Exact idle, dead, missing, unreadable, and ambiguous endpoints retain their
# existing paths, and an already-classified quiet pane still reaches
# wedge_timer_check.
unknown_alive_stale_bound() {  # <window> <task>
  local win=$1 task=$2 meta verdict agent_alive
  [ -n "$task" ] || return 1
  meta="$STATE/$task.meta"
  if [ -f "$meta" ]; then
    verdict=$(fm_busy_classify_meta "$meta" "$task" "$STATE")
  else
    verdict=$(fm_busy_classify "$(window_backend "$win")" "$win" "$(window_harness "$win")" \
      "$task" "$STATE")
  fi
  [ "${verdict%% *}" = unknown ] || return 1
  agent_alive=$(fm_backend_agent_alive "$(window_backend "$win")" "$win" 2>/dev/null) || agent_alive=unknown
  [ "$agent_alive" = alive ] || return 1
  unknown_alive_progressing "$task" || return 1
  STALE_WAIT_DECLARATION="unknown-alive:$task:$(window_backend "$win"):$win:$verdict"
  stale_wait_throttled "$(window_key "$win")" "$STALE_WAIT_DECLARATION"
}

unknown_alive_progressing() {  # <task>
  local task=$1 anchor cutoff stamp rc=1
  [ "$(age_of "$STATE/$task.status")" -lt "$STALE_ESCALATE_SECS" ] && return 0
  cutoff=$(( $(date +%s) - STALE_ESCALATE_SECS ))
  stamp=$(TZ=UTC0 date -d "@$cutoff" +%Y%m%d%H%M.%S 2>/dev/null) \
    || stamp=$(TZ=UTC0 date -r "$cutoff" +%Y%m%d%H%M.%S 2>/dev/null) \
    || return 1
  anchor=$(mktemp "$STATE/.unknown-alive-anchor.XXXXXX") || return 1
  TZ=UTC0 touch -t "$stamp" "$anchor" \
    && crew_worktree_written_since "$task" "$STATE" "$anchor" && rc=0
  rm -f "$anchor"
  return "$rc"
}

# Check and heartbeat cadence must survive actionable exits and restarts: the
# watcher may be relaunched before in-memory counters reach their threshold on a
# busy fleet. Persist the schedule as file mtimes instead.
age_of() {  # seconds since file mtime; "due immediately" if missing
  local f=$1 m now
  [ -e "$f" ] || [ -L "$f" ] || { echo 999999; return; }
  m=$(stat_mtime "$f") || { echo 999999; return; }
  fm_epoch_seconds_to now
  [ "$m" -le "$now" ] || { echo 999999; return; }
  echo $(( now - m ))
}

# The coverage scan is liveness repair, not discovery: each source's own child
# publishes its results. Rerunning it back to back on an unchanged registry and
# Lavish store only repeats the same answer, so it runs when a registration,
# the home's Lavish folder or the Lavish session store is newer than the last
# scan, and otherwise once EVENTS_INTERVAL has passed. An input as new as the
# marker counts as changed, so a write in the scan's own second is not missed.
watcher_events_due() {
  local mark="$STATE/.events-scanned" input
  [ -e "$mark" ] || return 0
  for input in "$STATE"/procevent/*.source "$FM_HOME/.lavish" \
    "${LAVISH_AXI_STATE_DIR:-$HOME/.lavish-axi}/state.json"; do
    [ -e "$input" ] || continue
    [ "$mark" -nt "$input" ] || return 0
  done
  [ "$(age_of "$mark")" -ge "$EVENTS_INTERVAL" ]
}

# Stamp before scanning so an input written during the scan is newer and
# brings the next scan forward.
watcher_events_mark() {
  : > "$STATE/.events-scanned" || true
}

# bin/fm-inactive-reconcile.sh owns the inactive-outcome scan cadence. In a
# main home its scan does nothing until its record is FM_INACTIVE_RECONCILE_SECS
# old, so starting its bounded worker every poll only loaded it to learn that.
# A secondmate home (per-poll ledger pass), the scan's test clock, and a setting
# the script rejects still start it, so its own decision and errors stand.
watcher_inactive_due() {
  local secs=${FM_INACTIVE_RECONCILE_SECS:-900} budget=${FM_INACTIVE_RECONCILE_BUDGET_SECS:-10}
  local mark="$STATE/.inactive-outcome-reconcile"
  [ ! -e "$FM_HOME/.fm-secondmate-home" ] && [ ! -L "$FM_HOME/.fm-secondmate-home" ] || return 0
  [ -z "${FM_INACTIVE_RECONCILE_NOW:-}" ] || return 0
  case "$secs$budget" in *[!0-9]*) return 0 ;; esac
  [ "$secs" -ge 60 ] && [ "$secs" -le 1800 ] || return 0
  [ "$budget" -ge 1 ] && [ "$budget" -le 30 ] || return 0
  [ -f "$mark" ] && [ ! -L "$mark" ] || return 0
  [ "$(age_of "$mark")" -ge "$secs" ]
}

# bin/fm-fleet-ledger.sh owns state/.fleet-ledger-captured: the start of its
# last complete capture pass. Its per-poll capture only has work when a status
# log, spool entry, or liveness file is not older than that record, so the
# watcher starts it then rather than on every cycle. Builtins only.
watcher_fleet_capture_due() {
  local mark="$STATE/.fleet-ledger-captured" f
  [ -e "$CONFIG/fleet-ledger" ] || return 1
  [ -f "$mark" ] || return 0
  for f in "$STATE"/.fleet-ledger-spool/* "$STATE"/.fleet-liveness/*.json; do
    [ ! -e "$f" ] || return 0
  done
  for f in "$STATE"/*.status; do
    [ -f "$f" ] || continue
    [ "$mark" -nt "$f" ] || return 0
  done
  return 1
}

# Layer 2 + 3 signal scan: status files and turn-end markers.
# Each file is compared against its persisted reported signature in .seen-* rather
# than mtime-vs-a-startup-touch, so signals that land while no watcher is running
# are caught by the next one and same-second writes cannot slip through a strict
# -nt comparison.
# Status signatures include observable file and readability state, while turn-end
# markers use a versioned size-and-mtime signature.
# A status file is asked the wider wake question instead, so it also stays quiet
# when the only bytes it grew past the classified offset are this home's own
# bookkeeping appends; fm_wake_signal_seen_current (bin/fm-wake-lib.sh) owns that
# rule and every other signature change still reads as unreported.
# Prints one "<seen-file>\t<sig>\t<file>" line per changed file.
# The caller records reported state only after surfacing or intentional absorption,
# and commits a status classification position only after a successful span read.
scan_signals() {
  local f sig sf exclude marker_sig task scope=signals now rc record status_error needs_decision
  local watch_scan_rows watch_scan_completed='' scan_sig scan_prior
  # A remote mate's own parent channel is not a self-home task status log; the
  # home-shape-aware exclusion and its precedent live in
  # status_scan_parent_channel_exclude (fm-classify-lib.sh).
  exclude=$(status_scan_parent_channel_exclude "$STATE")
  if [ "${1:-}" = turns ]; then
    scope=turns
    set -- "$STATE"/*.turn-ended
  else
    [ "${1:-}" != waits ] || scope='wait-signals'
    set -- "$STATE"/*.status
  fi
  if [ "$#" -eq 1 ] && [ ! -e "$1" ] && [ ! -L "$1" ]; then return 0; fi
  fm_epoch_seconds_to now
  watcher_scan_inputs "$scope" "$now"
  for f in "$@"; do
    [ "$f" = "$exclude" ] && continue
    if [ ! -e "$f" ]; then
      case "$f" in *.status) [ -L "$f" ] || continue ;; *) continue ;; esac
    fi
    task=${f##*/}; task=${task%.*}
    watcher_scan_lookup "$task"
    [ "$scan_sig" != closed ] || continue
    if [ -n "$scan_prior" ]; then
      watch_scan_completed+="$task"$'\t'"$scan_prior"$'\n'
      continue
    fi
    fm_wake_signal_sig "$f" sig || continue
    [ -n "$sig" ] || continue
    fm_wake_signal_seen_path_to sf "$STATE" "$f"
    if [ "$scope" != turns ]; then
      if ! fm_wake_signal_seen_current "$STATE" "$f" "$sig"; then
        rc=0
        if [ "$scope" = wait-signals ]; then
          worker_wait_signal_record "$f" || rc=$?
        fi
        case "$rc" in
          0) printf '%s\t%s\t%s\n' "$sf" "$sig" "$f"; continue ;;
          1) ;; # No urgent wait. Ordinary delivery still owns this status.
          *) continue ;;
        esac
      fi
    elif [ ! -f "$sf" ] || ! marker_sig=$(< "$sf") ||
      [ "$sig" != "$marker_sig" ]; then
      printf '%s\t%s\t%s\n' "$sf" "$sig" "$f"
      continue
    fi
    if [ -n "$scan_sig" ]; then
      watch_scan_completed+="$task"$'\t'"$scan_sig"$'\t'"$now"$'\t0\t0\t0\t0\n'
    fi
  done
  watcher_scan_record "$scope"
}

# Deliver a durably queued process-event result to firstmate. Publication is
# owned by bin/fm-procevent.sh - by the runner at capture time and by reconcile's
# re-announcement - so this decides only whether a queued check record has been
# surfaced yet, then reports it through the same actionable exit every other wake
# uses. Without it a captured result sits on the queue until something else
# happens to wake firstmate, which is exactly the missed delivery this repairs.
# Dedup uses the same .seen-* discipline as scan_signals: the durable record is
# always written before its marker, so nothing is suppressed before it is queued,
# and re-announcement, drain-time deduplication, and the handled acknowledgement
# keep their existing owners untouched.
procevent_surfaced_marker() {  # <queue-key>
  printf '%s/.seen-procevent-%s' "$STATE" "$(printf '%s' "$1" | LC_ALL=C od -An -tx1 | tr -d ' \n')"
}

# Reuse the process-event owner's delivered marker on every delivery path.
# Only a captured result that is still unhandled can become due again.
procevent_queue_key_due() {  # <key>
  local marker id seq result
  id=${1#procevent:}; seq=${id##*:}; id=${id%:*}
  if [[ $seq != *[!0-9]* ]] && [ -n "$seq" ] && fm_procevent_source_id_valid "$id" &&
    fm_procevent_is_handled "$STATE" "$id" "$seq"; then
    return 1
  fi
  marker=$(procevent_surfaced_marker "$1")
  [ -e "$marker" ] || return 0
  case "$seq" in ''|*[!0-9]*) return 1 ;; esac
  fm_procevent_source_id_valid "$id" || return 1
  result="$STATE/procevent-inbox/$id.$seq.result"
  [ -f "$result" ] && [ "$(age_of "$marker")" -ge 300 ]
}

procevent_surface_after_output() {
  local output_status=$1 key marker tmp status=0
  if [ "$output_status" -eq 0 ]; then
    for key in $PROCEVENT_SURFACED; do
      marker=$(procevent_surfaced_marker "$key")
      tmp=$(umask 077; mktemp "$STATE/.seen-procevent.XXXXXX") || { status=1; continue; }
      if ! mv -f -- "$tmp" "$marker"; then
        rm -f -- "$tmp"
        status=1
      fi
    done
  fi
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  return "$status"
}

procevent_surface_queued() {
  local key marker id seq result adapter line
  # Task-owned results need the same backstop even when they never had a
  # primary wake. Use the existing queue and seen marker for deduplication.
  while IFS= read -r result; do
    [ "$(age_of "$result")" -ge 300 ] || continue
    id=$(fm_procevent_result_source_id "$result")
    seq=$(fm_procevent_result_sequence "$result")
    fm_procevent_source_id_valid "$id" || continue
    adapter=$(fm_procevent_result_adapter "$result" 2>/dev/null || true)
    line=$(fm_procevent_event_line "$adapter" "$id" "$seq") || continue
    key="procevent:$id:$seq"
    marker=$(procevent_surfaced_marker "$key")
    [ ! -e "$marker" ] || [ "$(age_of "$marker")" -ge 300 ] || continue
    # Share the source-then-queue publication order with reconcile, because
    # the capture's owner may acknowledge it while this scan runs.
    fm_procevent_source_lock_try_acquire "$id" || continue
    if ! fm_procevent_is_handled "$STATE" "$id" "$seq" && fm_lock_try_acquire "$FM_WAKE_QUEUE_LOCK"; then
      fm_wake_append_locked check "$key" "check: $line" try || true
      fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    fi
    fm_procevent_source_lock_release "$id"
  done < <(fm_procevent_pending "$STATE")
  procevent_surface_published
}

# Recovery already knows an actionable row. Deliver the actual result and
# its acknowledgement marker without running the pending-source scan first.
procevent_surface_published() {
  local key reason captured="" stranded="" unstarted="" unattended="" grant='' epoch seq kind payload
  PROCEVENT_SURFACED=
  [ -s "$FM_WAKE_QUEUE" ] || return 0
  fm_lock_try_acquire "$FM_WAKE_QUEUE_LOCK" || return 0
  if fm_wake_branch_grant_live "$STATE/.branch-eligible-rows" "$STATE/.branch-eligible-owner"; then
    grant="$STATE/.branch-eligible-rows"
  fi
  while IFS=$'\t' read -r epoch seq kind key payload; do
    [ "$kind" = check ] || continue
    case "$key" in procevent:*) ;; *) continue ;; esac
    case "$PROCEVENT_SURFACED " in *" $key "*) continue ;; esac
    fm_wake_notice_presentable check "$key" "$payload" '' "$epoch" "$seq" || continue
    [ "$FM_WAKE_ROW_STATE" != companion ] || continue
    procevent_queue_key_due "$key" || continue
    PROCEVENT_SURFACED="$PROCEVENT_SURFACED $key"
    # A stranded source or one whose launch never proved itself is the opposite
    # of a captured result: nothing is collecting for it. Headlining either as
    # a capture would present it as healthy, which is the shape of defect
    # these wakes exist to surface.
    case "$key" in
      procevent:*:stranded:*) stranded="$stranded $key" ;;
      procevent:*:launch-failed:*) unstarted="$unstarted $key" ;;
      procevent:*:unattended:*) unattended="$unattended $key" ;;
      *) captured="$captured $key" ;;
    esac
  done < <(_fm_wake_filter_pending_rows main "$grant" '' < "$FM_WAKE_QUEUE")
  if [ -z "$PROCEVENT_SURFACED" ]; then
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    return 0
  fi
  reason="check:"
  [ -z "$captured" ] || reason="$reason process-event result captured:$captured"
  if [ -n "$stranded" ]; then
    [ "$reason" = "check:" ] || reason="$reason;"
    reason="$reason process-event source stranded:$stranded"
  fi
  if [ -n "$unstarted" ]; then
    [ "$reason" = "check:" ] || reason="$reason;"
    reason="$reason process-event source failed to start:$unstarted"
  fi
  if [ -n "$unattended" ]; then
    [ "$reason" = "check:" ] || reason="$reason;"
    reason="$reason unattended Lavish board:$unattended"
  fi
  # shellcheck disable=SC2034 # Consumed by wake() in the separately linted transition owner.
  FM_WAKE_POST_OUTPUT_ACTION=procevent_surface_after_output
  wake "$reason"
}

run_check_process() {
  local c=$1
  shift
  if [ "${FM_CHECK_FORCE_FALLBACK:-0}" != 1 ] && command -v timeout >/dev/null 2>&1; then
    exec timeout "$CHECK_TIMEOUT" bash "$c" "$@"
  elif [ "${FM_CHECK_FORCE_FALLBACK:-0}" != 1 ] && command -v gtimeout >/dev/null 2>&1; then
    exec gtimeout "$CHECK_TIMEOUT" bash "$c" "$@"
  else
    # shellcheck disable=SC2016  # single quotes are deliberate: Perl expands its own variables.
    exec perl -e '
      use POSIX qw(WIFEXITED WEXITSTATUS WIFSIGNALED WTERMSIG);

      my ($timeout, $owned) = splice @ARGV, 0, 2;
      my $pid = fork;
      die "fork failed" unless defined $pid;
      if (!$pid) {
        setpgrp(0, 0) unless $owned;
        exec @ARGV or exit 127;
      }

      my $group = $owned ? getpgrp(0) : $pid;
      my $stop = sub {
        $SIG{HUP} = $SIG{INT} = $SIG{TERM} = "IGNORE";
        kill "TERM", -$group;
        select undef, undef, undef, 0.2;
        kill "KILL", -$group;
        waitpid $pid, 0;
        exit 124;
      };
      local $SIG{ALRM} = $stop;
      local $SIG{HUP} = $stop;
      local $SIG{INT} = $stop;
      local $SIG{TERM} = $stop;
      alarm $timeout;
      exit 1 unless waitpid($pid, 0) == $pid;
      my $status = $?;
      exit WEXITSTATUS($status) if WIFEXITED($status);
      exit 128 + WTERMSIG($status) if WIFSIGNALED($status);
      exit 1;
    ' "$CHECK_TIMEOUT" "${FM_CHECK_OWNED_GROUP:-0}" bash "$c" "$@"
  fi
}

run_check() {
  ( run_check_process "$@" ) 2>/dev/null || true
}

FM_ACTIVE_CHECK_PID=
FM_ACTIVE_CHECK_PGID=
FM_CHECK_OUTPUT=
FM_CHECK_RESULT=
FM_CHECK_SIGNAL_PENDING=

fm_check_output_cleanup() {
  [ -z "$FM_CHECK_OUTPUT" ] || rm -f -- "$FM_CHECK_OUTPUT"
  FM_CHECK_OUTPUT=
}

fm_active_check_stop() {
  local pid=${FM_ACTIVE_CHECK_PID:-} pgid=${FM_ACTIVE_CHECK_PGID:-} i
  [ -n "$pid" ] || [ -n "$pgid" ] || return 0
  [ -z "$pgid" ] || kill -TERM -- "-$pgid" 2>/dev/null || true
  [ -z "$pid" ] || kill -TERM "$pid" 2>/dev/null || true
  i=0
  while [ -n "$pgid" ] && kill -0 -- "-$pgid" 2>/dev/null && [ "$i" -lt 20 ]; do
    sleep 0.01
    i=$((i + 1))
  done
  [ -z "$pgid" ] || kill -KILL -- "-$pgid" 2>/dev/null || true
  [ -z "$pid" ] || kill -KILL "$pid" 2>/dev/null || true
  [ -z "$pid" ] || wait "$pid" 2>/dev/null || true
  i=0
  while [ -n "$pgid" ] && kill -0 -- "-$pgid" 2>/dev/null && [ "$i" -lt 100 ]; do
    sleep 0.01
    i=$((i + 1))
  done
  if [ -n "$pgid" ] && kill -0 -- "-$pgid" 2>/dev/null; then
    return 1
  fi
  FM_ACTIVE_CHECK_PID=
  FM_ACTIVE_CHECK_PGID=
}

# Stop-signal dispositions, installed with the EXIT trap below. HUP and TERM
# keep bash's native fatal-signal handling, which runs watcher_cleanup through
# the EXIT trap and then exits on every supported bash. A trap body such as
# 'exit 1' is not reliable for them: bash 5.2 runs a pending trap inside the
# parse of the next command substitution, the body then fails to parse ("trap:
# line 2: unexpected EOF while looking for matching `)'", or nothing at all),
# and the signal is consumed, so a stop request could leave this watcher
# polling forever while its stopper waits (fixed upstream in bash 5.3). Bash
# 3.2 holds HUP and TERM until a running command substitution's child exits, so
# fm_backend_capture pane reads go through watcher_capture instead. INT keeps
# its trap because bash ignores a direct SIGINT while a child runs.
watcher_stop_signals() {
  trap - HUP TERM
  trap 'exit 1' INT
}

run_check_capture() {
  local pgid
  fm_check_output_cleanup
  FM_CHECK_RESULT=
  FM_CHECK_OUTPUT=$(mktemp "$STATE/.fm-check-output.XXXXXX") || return 1
  chmod 0600 "$FM_CHECK_OUTPUT" || { fm_check_output_cleanup; return 1; }
  FM_CHECK_SIGNAL_PENDING=
  # Defer stop signals only until the check's process group is recorded for
  # watcher_cleanup. Keep command substitutions out of this window: bash 5.2
  # can drop a trap that is pending when one is parsed (watcher_stop_signals).
  trap 'FM_CHECK_SIGNAL_PENDING=1' HUP INT TERM
  set -m
  if [ "${capture_check_diagnostic:-0}" = 1 ]; then
    ( FM_CHECK_OWNED_GROUP=1 run_check_process "$@" ) > "$FM_CHECK_OUTPUT" 2>&1 &
  else
    ( FM_CHECK_OWNED_GROUP=1 run_check_process "$@" ) > "$FM_CHECK_OUTPUT" 2>/dev/null &
  fi
  FM_ACTIVE_CHECK_PID=$!
  FM_ACTIVE_CHECK_PGID=$FM_ACTIVE_CHECK_PID
  set +m
  watcher_stop_signals
  [ -z "$FM_CHECK_SIGNAL_PENDING" ] || exit 1
  pgid=$(ps -o pgid= -p "$FM_ACTIVE_CHECK_PID" 2>/dev/null | tr -d '[:space:]')
  if [ -n "$pgid" ] && [ "$pgid" != "$FM_ACTIVE_CHECK_PGID" ]; then
    fm_active_check_stop || true
    fm_check_output_cleanup
    return 1
  fi
  if [ "${serve_priority_while_waiting:-0}" = 1 ] && [ -z "${WATCHER_STAGE_NAME:-}" ]; then
    while fm_pid_alive "$FM_ACTIVE_CHECK_PID"; do
      watcher_require_owner
      watcher_surface_priority_queue status
      sleep 1
    done
  fi
  FM_CHECK_EXIT_STATUS=0
  wait "$FM_ACTIVE_CHECK_PID" 2>/dev/null || FM_CHECK_EXIT_STATUS=$?
  FM_ACTIVE_CHECK_PID=
  fm_active_check_stop || return 1
  FM_CHECK_RESULT=$(cat "$FM_CHECK_OUTPUT" 2>/dev/null || true)
  fm_check_output_cleanup
}

watcher_has_lane_policy() {
  [ -e "$SCRIPT_DIR/../defaults/config/lane-capacity-policy" ] ||
    [ -L "$SCRIPT_DIR/../defaults/config/lane-capacity-policy" ] ||
    [ -e "$CONFIG/lane-capacity-policy" ] || [ -L "$CONFIG/lane-capacity-policy" ] ||
    [ -e "$CONFIG/lane-capacity" ] || [ -L "$CONFIG/lane-capacity" ]
}

# Capacity reads are safe to abandon when a durable wake ends the current
# cycle. Keep the original result and timeout semantics for custom checks.
watcher_capacity_query() {
  # The live capacity scan has exceeded the custom-check limit. Bound this
  # read separately so an unavailable verdict defers admission.
  local serve_priority_while_waiting=1 CHECK_TIMEOUT=90
  if [ -z "${WATCHER_PID:-}${WATCHER_STAGE_NAME:-}" ]; then
    if [ "${capture_check_diagnostic:-0}" = 1 ]; then
      FM_CHECK_RESULT=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
        bash "$SCRIPT_DIR/fm-capacity.sh" "$@" 2>&1)
    else
      FM_CHECK_RESULT=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
        bash "$SCRIPT_DIR/fm-capacity.sh" "$@" 2>/dev/null)
    fi
    return $?
  fi
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    run_check_capture "$SCRIPT_DIR/fm-capacity.sh" "$@" || return 1
  return "$FM_CHECK_EXIT_STATUS"
}

FM_CAPTURE_OUTPUT=
WATCHER_CAPTURE=

fm_capture_output_cleanup() {
  [ -z "$FM_CAPTURE_OUTPUT" ] || rm -f -- "$FM_CAPTURE_OUTPUT"
  FM_CAPTURE_OUTPUT=
}

# watcher_capture: fm_backend_capture into WATCHER_CAPTURE with its exit status.
# The read runs as a waited background process group rather than inside $(...),
# so a stop is not held for a blocked read (watcher_stop_signals). The group is
# recorded like a check's, so watcher_cleanup stops a read still in flight.
watcher_capture() {  # <backend> <target> <lines> [expected-label]
  local rc pgid
  fm_capture_output_cleanup
  WATCHER_CAPTURE=
  FM_CAPTURE_OUTPUT=$(mktemp "$STATE/.fm-capture-output.XXXXXX") || return 1
  FM_CHECK_SIGNAL_PENDING=
  trap 'FM_CHECK_SIGNAL_PENDING=1' HUP INT TERM
  # The group's stderr is redirected before the fork: bash 3.2 on macOS can
  # print a harmless "child setpgid ... Operation not permitted" race from the
  # child before the command's own redirections apply.
  set -m
  { fm_backend_capture "$@" < /dev/null > "$FM_CAPTURE_OUTPUT" & } 2>/dev/null
  FM_ACTIVE_CHECK_PID=$!
  FM_ACTIVE_CHECK_PGID=$FM_ACTIVE_CHECK_PID
  set +m
  watcher_stop_signals
  [ -z "$FM_CHECK_SIGNAL_PENDING" ] || exit 1
  pgid=$(ps -o pgid= -p "$FM_ACTIVE_CHECK_PID" 2>/dev/null | tr -d '[:space:]')
  if [ -n "$pgid" ] && [ "$pgid" != "$FM_ACTIVE_CHECK_PGID" ]; then
    fm_active_check_stop || true
    fm_capture_output_cleanup
    return 1
  fi
  wait "$FM_ACTIVE_CHECK_PID"
  rc=$?
  FM_ACTIVE_CHECK_PID=
  fm_active_check_stop || { fm_capture_output_cleanup; return 1; }
  WATCHER_CAPTURE=$(cat "$FM_CAPTURE_OUTPUT" 2>/dev/null || true)
  fm_capture_output_cleanup
  return "$rc"
}

# Use the signal's own write time across polls and rearms. The terminal wait
# observes this deadline while the rest of the poll continues to run.
signal_grace_remaining() {  # <pending-signal-rows> [output: SIGNAL_GRACE_REMAINING]
  local now newest=0 mtime sf sig f linger left
  now=$(date +%s)
  while IFS=$'\t' read -r sf sig f; do
    [ -n "$sf" ] || continue
    mtime=$(fm_path_mtime "$f") || mtime=$now
    [ "$mtime" -le "$newest" ] || newest=$mtime
  done <<EOF
$1
EOF
  linger=$((SIGNAL_GRACE - (now - newest)))
  if [ -n "${FM_WATCH_CHECKPOINT_DEADLINE:-}" ]; then
    left=$((FM_WATCH_CHECKPOINT_DEADLINE - now - SIGNAL_DELIVERY_MARGIN))
    [ "$linger" -le "$left" ] || linger=$left
  fi
  SIGNAL_GRACE_REMAINING=$((linger > 0 ? linger : 0))
}

signal_grace_pending() {  # <pending-signal-rows> <deadline-variable>
  local name=$2 deadline=${!2:-0}
  if [ -n "$1" ]; then
    if [ "$deadline" -eq 0 ]; then
      signal_grace_remaining "$1"
      deadline=$((SECONDS + SIGNAL_GRACE_REMAINING))
    fi
    if [ "$SECONDS" -lt "$deadline" ]; then
      printf -v "$name" '%s' "$deadline"
      return 0
    fi
  fi
  printf -v "$name" '%s' 0
  return 1
}

# A complete final message without a declaration needs supervision.
# Exit 1 for a settled suppression, 2 for evidence that may still arrive.
worker_undeclared_message() {  # <turn-ended-file> [pending-transcript-key]
  local task meta kind last activity sessions harness launch started model effort
  task=${1##*/}; task=${task%.turn-ended}
  case "$task" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  meta="$STATE/$task.meta"
  [ -f "$1" ] && [ -f "$meta" ] || return 1
  kind=$(fm_meta_get "$meta" kind)
  case "$kind" in ship|scout|host) ;; *) return 1 ;; esac
  [ ! -e "$STATE/$task.parked" ] || return 1
  last=$(last_status_line "$STATE/$task.status")
  status_is_captain_relevant "$last" && return 1
  status_file_has_declared_wait "$STATE/$task.status" && return 1
  [ -z "$(status_own_open_decisions "$STATE/$task.status" "$kind")" ] || return 1
  worker_owns_waiting_job "$task" "$kind" && return 1
  crew_is_provably_working "$task" && return 2
  sessions=$(fm_meta_get "$meta" sessions_file)
  [ -n "$sessions" ] || return 2
  launch=$(fm_meta_get "$meta" spawn_gen)
  [ -n "$launch" ] || launch=$(fm_meta_get "$meta" busy_gen)
  started=$(fm_meta_get "$meta" spawned_at)
  harness=$(fm_meta_get "$meta" harness)
  model=$(fm_meta_get "$meta" model)
  effort=$(fm_meta_get "$meta" effort)
  activity=$(fm_busy_classify_meta "$meta" "$task" "$STATE")
  local FM_WORKER_MESSAGE_TURN_END="$1"
  export FM_WORKER_MESSAGE_TURN_END
  if [ "$#" -gt 1 ]; then
    local FM_WORKER_MESSAGE_RETRY_KEY="$2"
    export FM_WORKER_MESSAGE_RETRY_KEY
  fi
  case "${activity%% *}:$harness" in
    idle:codex|unknown:codex)
      python3 "$SCRIPT_DIR/fm-worker-message.py" "$sessions" "$launch" "$started" "$harness" "$model" "$effort" --codex-idle ;;
    idle:*) python3 "$SCRIPT_DIR/fm-worker-message.py" "$sessions" "$launch" "$started" "$harness" "$model" "$effort" ;;
    *) return 2 ;;
  esac
}

# A marker can precede its session binding, transcript flush, or idle verdict.
# Leave it unread until a classification can be committed or this retry window
# expires. The ordinary idle supervision remains in effect after expiration.
# A Codex worker whose notify callback never arrives (seen after a resume)
# would sit idle with its pane open: no turn-end marker, so nothing parks or
# reminds it. Every FM_CODEX_TURN_BACKSTOP_SECS one background reader marks the
# turn end its rollout already shows; the next pass handles it as usual.
CODEX_TURN_BACKSTOP_PID=
codex_turn_backstop_tick() {
  if [ -n "$CODEX_TURN_BACKSTOP_PID" ]; then
    kill -0 "$CODEX_TURN_BACKSTOP_PID" 2>/dev/null && return 0
    wait "$CODEX_TURN_BACKSTOP_PID" 2>/dev/null || true
    CODEX_TURN_BACKSTOP_PID=
  fi
  [ "$(age_of "$STATE/.codex-turn-backstop")" -ge "${FM_CODEX_TURN_BACKSTOP_SECS:-120}" ] || return 0
  touch "$STATE/.codex-turn-backstop" 2>/dev/null || return 0
  (
    set -o pipefail
    wake() { :; }  # The polling owner presents the durable rows.
    python3 "$SCRIPT_DIR/fm-codex-activity.py" turn-backstop "$STATE" --failures |
      while IFS=$'\t' read -r task activity failure category message; do
        [[ $activity == 'unknown codex-'* && -n $failure ]] || continue
        worker_report_turn_failure "$task" "$failure" "$category" "$message" || exit 1
      done
  ) </dev/null >/dev/null 2>&1 &
  CODEX_TURN_BACKSTOP_PID=$!
}

process_worker_turn_ends() {
  local pending sf sig f task rc excerpt progress_pending reason cached_key prior revision queued=0 settled=0
  pending=$(scan_signals turns)
  signal_grace_pending "$pending" TURN_GRACE_DUE_AT && return 0
  [ -n "$pending" ] || return 0
  while IFS=$'\t' read -r sf sig f; do
    [ -n "$sf" ] || continue
    task=${f##*/}; task=${task%.turn-ended}
    prior=$(cat "$sf" 2>/dev/null || true)
    cached_key=
    case "$prior" in "pending:$sig:"*) cached_key=${prior#"pending:$sig:"} ;; esac
    rc=0
    excerpt=$(worker_undeclared_message "$f" "$cached_key") || rc=$?
    [ "$sig" = "$(fm_wake_signal_sig "$f")" ] || continue
    case "$rc" in
      0)
        excerpt=$(printf '%s\n' "$excerpt" | python3 "$SCRIPT_DIR/fm-redact-log.py") || continue
        reason="check: worker $task stopped without declared status; last message: $excerpt"
        progress_pending=$(cat "$STATE/.progress-reconciliation" 2>/dev/null || true)
        [ -z "$progress_pending" ] || reason="$reason; progress reconciliation: $progress_pending"
        # Classification already ran. Keep the row durable even if delivery's
        # live-state recheck sees another transient or a subsequent declaration.
        revision=''
        if codex_primary_owner; then
          revision=$(python3 "$SCRIPT_DIR/fm-worker-message.py" idle-revision "$STATE" "$task") || revision=''
        fi
        fm_wake_append_try check "worker-message:$task" "$reason" || rc=$?
        [ "$rc" -ne 75 ] || break
        [ "$rc" -eq 0 ] || exit 1
        [ -z "$revision" ] || fm_primary_wake_record "$STATE/.idle-reviewed-$task" "$revision" || exit 1
        queued=1 ;;
      1) watch_info_record signal "$f (declared, superseded or ineligible turn end)" ;;
      *)
        if [ "$(fm_path_age "$f")" -lt "$TURN_END_SETTLE_SECS" ]; then
          # A pending signature does not match scan_signals' settled signature.
          # It only saves parsing a transcript already found incomplete.
          if [ -n "$excerpt" ] && [ "$cached_key" != "$excerpt" ]; then
            [ -n "$cached_key" ] || triage_log "pending worker turn end: $task (incomplete transcript)"
            printf 'pending:%s:%s' "$sig" "$excerpt" > "$sf"
          fi
          continue
        fi
        watch_info_record signal "$f (no settled turn evidence within ${TURN_END_SETTLE_SECS}s)" ;;
    esac
    printf '%s' "$sig" > "$sf" || exit 1
    settled=1
  done < <(scan_signals turns)
  [ "$settled" = 0 ] || home_summary_changed
  [ "$queued" = 0 ] || wake 'check: worker completed a message without declared status; inspect the queued message'
}

# 0 when a signaled status file carries
# a captain-relevant event or parent-directed secondmate content in the bytes appended since this watcher
# last classified it. The start offset is the
# classified-position field in that file's .seen-* marker, and fm-classify-lib.sh's
# status-span contract owns both that format and what counts as actionable in
# the span. Reading the SPAN rather than the last line is what stops a later
# routine append - a `working:` note landing inside SIGNAL_GRACE below - from
# hiding the `needs-decision`, `blocked`, `failed`, or `done` event that arrived
# just before it: the .seen-* marker advances either way, so an event absorbed
# here is never re-read. Turn-end markers are handled by process_worker_turn_ends.
# Also populates FM_SIGNAL_NEEDS_DECISION_FILES (space-separated status-file
# paths) with exactly the files whose newly classified span carries one of the
# decision-owned classes defined by the status-span contract, so the caller can
# route those - and only those - signal rows as main-only
# (docs/supervision-branch.md). Stale and heartbeat rows retain their existing
# eligibility rules.
signal_files_actionable() {  # <status-file> ...
  local f record rest endpoint ident needs_decision status_error rc found=1
  FM_SIGNAL_SURFACE_ENDPOINTS=''
  FM_SIGNAL_NEEDS_DECISION_FILES=''
  FM_SIGNAL_ACTIONABLE_FILES=''
  FM_SIGNAL_ERROR_FILES=''
  for f in "$@"; do
    case "$f" in
      *.status) ;;
      *) continue ;;
    esac
    [ -e "$f" ] || [ -L "$f" ] || continue
    record=''; needs_decision=0; status_error=0
    status_span_first_actionable_record "$f" \
      "$(fm_wake_signal_seen_size "$STATE" "$f")" record needs_decision status_error
    rc=$?
    [ "$rc" -eq 1 ] && [ -z "$record" ] && continue
    if [ "$rc" -eq 2 ]; then
      # Could not classify this log. Surface it rather than absorbing it, and
      # record NO classified endpoint for it below, so its content is classified
      # again once it is readable. The wake signature still advances, which is
      # what bounds this to one report per distinct file state.
      found=0
      FM_SIGNAL_ACTIONABLE_FILES="$FM_SIGNAL_ACTIONABLE_FILES $f"
      continue
    fi
    [ "$status_error" = 0 ] || FM_SIGNAL_ERROR_FILES="$FM_SIGNAL_ERROR_FILES $f"
    endpoint=${record%%$'\t'*}; rest=${record#*$'\t'}; ident=${rest%%$'\t'*}
    FM_SIGNAL_SURFACE_ENDPOINTS="${FM_SIGNAL_SURFACE_ENDPOINTS}${f}"$'\t'"${endpoint}"$'\t'"${ident}"$'\n'
    if [ "$needs_decision" -eq 1 ]; then
      FM_SIGNAL_NEEDS_DECISION_FILES="${FM_SIGNAL_NEEDS_DECISION_FILES} ${f}"
    fi
    if [ "$rc" -eq 0 ] || [ "$needs_decision" -eq 1 ] \
      || { [ "$(_fm_status_kind "$f")" = secondmate ] \
        && ! _fm_secondmate_status_new_lines_routine "$f" "$STATE"; }; then
      found=0
      FM_SIGNAL_ACTIONABLE_FILES="$FM_SIGNAL_ACTIONABLE_FILES $f"
    fi
  done
  return "$found"
}

# Waiting workers take priority over slow checks and signal coalescing. Older
# briefs still append directly; new briefs queue through fm-task-status.sh.
worker_wait_signal_record() { # <status-file> -> record, needs_decision and status_error
  record=''; status_error=0; needs_decision=0
  status_span_first_actionable_record "$1" "$(fm_wake_signal_seen_size "$STATE" "$1")" record needs_decision status_error ||
    return "$?"
  printf '%s\n' "${record#*$'\t'*$'\t'}" | grep -Eq '(^| ; )(needs-decision|blocked)( |:)'
}

worker_wait_signal_tick() {
  local pending sf sig f record rest endpoint ident reason status_error needs_decision rc
  pending=$(scan_signals waits)
  while IFS=$'\t' read -r sf sig f; do
    case "$f" in *.status) ;; *) continue ;; esac
    worker_wait_signal_record "$f" || continue
    if [ "$needs_decision" = 1 ]; then
      reason="needs-decision: $f"
    else
      reason="signal: $f"
    fi
    [ "$status_error" = 0 ] || reason="needs-decision: status-error: $f"
    rc=0
    watch_event_append_try signal "${f##*/}" "$reason" || rc=$?
    [ "$rc" -ne 75 ] || return 0
    [ "$rc" -eq 0 ] || exit 1
    endpoint=${record%%$'\t'*}; rest=${record#*$'\t'}; ident=${rest%%$'\t'*}
    fm_wake_status_seen_commit "$STATE" "$f" "$endpoint" "$ident" || true
    home_summary_changed
    wake "signal: $f"
  done <<EOF
$pending
EOF
}

# Acknowledging a status wake does not resolve the status or a relay request.
status_parked_unchanged() {  # <task>: 0 unchanged, 1 no parked snapshot, 2 changed
  local task=$1 marker="$STATE/.status-held-$1" sig
  # This poll's hold scan answers whether the row is parked and unfinished
  # without a backlog read per task; only an unavailable scan reads the row.
  pause_backlog_hold "$task" >/dev/null 2>&1
  if [ "${PAUSE_HOLD_SCAN:-}" = ready ] && [ "$PARKED_HOLD_IDS" != '?' ]; then
    case " $PARKED_HOLD_IDS " in
      *" $task "*) ;;
      *) rm -f -- "$marker"; return 1 ;;
    esac
  elif ! (
    # shellcheck source=/dev/null
    . "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
    # shellcheck source=/dev/null
    . "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
    fm_backlog_row_probe "${FM_DATA_OVERRIDE:-$FM_HOME/data}" "$task" &&
      [ "$FM_BACKLOG_ROW_HOLD_KIND" = parked ] &&
      [ "${FM_BACKLOG_ROW_STATE%% *}" != 'done' ]
  ); then
    rm -f -- "$marker"
    return 1
  fi
  sig=$(fm_wake_signal_sig "$STATE/$task.status") || return 1
  if [ ! -f "$marker" ]; then
    printf '%s' "$sig" > "$marker" || return 1
  fi
  [ "$(cat "$marker")" = "$sig" ] || return 2
}

# A worker can have several independently keyed decisions. Suppress its
# reminder only when each is held for that worker in the canonical backlog.
worker_decisions_have_calls() {
  local task=$1 kind=$2 rows key verb _note
  status_open_decisions "$STATE/$task.status" "$kind" rows || return 1
  [ -n "$rows" ] || return 1
  while IFS=$'\t' read -r key verb _note; do
    [ "$verb" = needs-decision ] && [ -n "$key" ] || return 1
    ! captain_call_absent_by_scan "$key" || return 1
    FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-captain-hold.sh" open "$key" --origin "$task" >/dev/null 2>&1 || return 1
  done <<< "$rows"
}

watcher_state_sweep() {
  local record target key live_keys=''
  # A parked receipt protects its recorded endpoint through park and resume.
  # The watcher is the only writer of these per-window observation markers.
  for record in "$STATE"/*.meta "$STATE"/*.parked; do
    [ -f "$record" ] || continue
    [ -r "$record" ] || return 1
    fm_backend_target_of_meta "$record" target || continue
    window_key "$target" key
    live_keys+="$key"$'\n'
  done
  python3 "$SCRIPT_DIR/fm-watch-state-sweep.py" "$STATE" "$FM_WAKE_QUEUE" <<< "$live_keys"
}

obligation_status_tick() {
  local meta task kind last verb gen sessions dir old prefix progress progress_var wt data active in_flight observed obligation_now declared
  local boundary stamp work_window=${FM_WORK_DEADLINE_SECONDS:-3600} obligation_interval
  data=${FM_DATA_OVERRIDE:-$FM_HOME/data}
  obligation_now=$(fm_platform_epoch) || obligation_now=
  obligation_interval=$(fm_obligation_interval) || return 1
  [[ $work_window =~ ^[1-9][0-9]{0,8}$ ]] || work_window=3600
  # Every task's observed progress from one process; a task the batch missed,
  # such as one recorded meanwhile, is observed on its own below.
  observed=$(python3 "$SCRIPT_DIR/fm-observed-progress.py" --tasks "$STATE" "$data" 2>/dev/null) || observed=
  watcher_index_rows observed-progress _fm_progress_ $'\t' "$observed"
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] || continue
    watcher_poll_progress
    task=${meta##*/}; task=${task%.meta}
    case "$task" in ''|*[!a-zA-Z0-9_.-]*) continue ;; esac
    # Each value is assigned in place: a command substitution forks the whole
    # watcher, and this loop ran about 250 of them per pass (8 Dec: 14-33 s).
    fm_meta_get "$meta" kind kind
    case "$kind" in host|scout|ship) ;; *) continue ;; esac
    status_current_line "$STATE/$task.status" "$kind" last
    status_worker_park_line "$STATE/$task.status" "$last" last
    status_line_verb "$last" verb
    case "$verb" in
      blocked|needs-decision|failed)
        if { [ "$verb" = blocked ] || [ "$verb" = needs-decision ]; } &&
          { task_captain_call_open "$task" || status_parked_unchanged "$task" ||
            { [ "$verb" = needs-decision ] && worker_decisions_have_calls "$task" "$kind"; }; }; then
          fm_obligation_clear "status-$task" || return 1
        else
          fm_obligation_observe "status-$task" "$verb" "$last" \
            "primary must reconcile $task and resolve its blocker or record the responsible actor and recheck: $last" \
            "$STATE/$task.status" "$task" || return 1
        fi ;;
      *) rm -f -- "$STATE/.status-held-$task"; fm_obligation_clear "status-$task" || return 1 ;;
    esac
    active=0; in_flight=0; progress=unknown
    case "$verb" in working|resolved) active=1; in_flight=1 ;; paused|blocked|needs-decision|captain-held) in_flight=1 ;; esac
    if [ "$active" = 1 ] || [ -z "$last" ]; then
      boundary=$(status_last_phase_line "$STATE/$task.status")
      _fm_status_at_epoch "$boundary" stamp || :
      fm_obligation_observe "work-$task" active-work "${boundary:-launch}" \
        "primary must verify the next step or prerequisite for $task with its worker and record a bounded recheck: ${boundary:-launch}" \
        "$meta" "$task" "$stamp" "$work_window" || return 1
    elif ! fm_task_notice_paused "$task"; then
      fm_obligation_clear "work-$task" || return 1
    fi
    if [ "$in_flight" = 1 ]; then
      progress=''
      ! watcher_index_name progress_var _fm_progress_ "$task" || progress=${!progress_var-}
      if [ -n "$progress" ]; then
        progress=${progress#?}
      else
        fm_meta_get "$meta" worktree wt
        progress=$(python3 "$SCRIPT_DIR/fm-observed-progress.py" "$data/$task/presentation.json" "$wt" "$data/$task" 2>/dev/null) || progress=unknown
      fi
      if [ "$progress" != unknown ] && [ -n "$progress" ]; then
        [ ! -e "$STATE/.progress-unknown-$task" ] || rm -f -- "$STATE/.progress-unknown-$task"
      else
        [ -e "$STATE/.progress-unknown-$task" ] || printf 'unknown\n' > "$STATE/.progress-unknown-$task" || return 1
      fi
    else
      [ ! -e "$STATE/.progress-unknown-$task" ] || rm -f -- "$STATE/.progress-unknown-$task"
    fi
    declared=
    [ "$active" != 1 ] || status_declared_wait_line "$STATE/$task.status" declared
    if [ "$active" = 1 ] && ! fm_task_parking_confirmed "$STATE/$task.parked" \
      && [ "$progress" != unknown ] && [ -n "$progress" ] \
      && [ -z "$declared" ] \
      && [ -z "$(status_own_open_decisions "$STATE/$task.status" "$kind")" ]; then
      fm_obligation_observe "progress-$task" no-progress "$progress" "$task: no observable deliverable progress; ask the worker for its prerequisite or a declared wait" "" "$task" || return 1
    else
      fm_obligation_clear "progress-$task" || return 1
    fi
    fm_meta_get "$meta" busy_gen gen
    fm_meta_get "$meta" sessions_file sessions
    dir=${sessions%/*}
    if [ -n "$gen" ] && [ -n "$sessions" ] && [ -s "$dir/relay-request-$gen" ] \
      && [ ! -s "$dir/relay-note-$gen.md" ]; then
      fm_obligation_observe "relay-$task" relay "$gen" "$task: context handoff remains unfinished" "$dir/relay-request-$gen" "$task" || return 1
    else
      fm_obligation_clear "relay-$task" || return 1
    fi
  done
  for old in "$STATE"/.obligation-status-* "$STATE"/.obligation-relay-* \
    "$STATE"/.obligation-stale-* "$STATE"/.obligation-pause-* "$STATE"/.obligation-close-* \
    "$STATE"/.obligation-progress-* "$STATE"/.obligation-work-* "$STATE"/.obligation-wait-*; do
    [ -f "$old" ] || continue
    prefix=${old##*/.obligation-}; task=${prefix#*-}
    [ -f "$STATE/$task.meta" ] || fm_obligation_clear "$prefix" || return 1
  done
  for old in "$STATE"/.progress-unknown-*; do
    [ -f "$old" ] || continue
    task=${old##*/.progress-unknown-}
    [ -f "$STATE/$task.meta" ] || rm -f -- "$old" || return 1
  done
  for old in "$STATE"/.status-held-*; do
    [ -f "$old" ] || continue
    task=${old##*/.status-held-}
    [ -f "$STATE/$task.meta" ] || rm -f -- "$old" || return 1
  done
  for old in "$STATE"/.pause-legacy-checked-* "$STATE"/.pause-notice-* "$STATE"/.pause-retries-* "$STATE"/.dependency-result-* "$STATE"/.dependency-request-* \
    "$STATE"/.worker-close-* "$STATE"/.worker-idle-* "$STATE"/.worker-kept-* "$STATE"/.worker-error-*; do
    [ -f "$old" ] || continue
    case "$old" in
      */.worker-close-refused-*) task=${old##*/.worker-close-refused-} ;;
      */.worker-close-*) task=${old##*/.worker-close-} ;;
      */.worker-idle-*) task=${old##*/.worker-idle-} ;;
      */.worker-error-*) task=${old##*/.worker-error-} ;;
      */.worker-kept-*) task=${old##*/.worker-kept-} ;;
      */.pause-notice-*) task=${old##*/.pause-notice-} ;;
      */.dependency-result-*) task=${old##*/.dependency-result-} ;;
      */.dependency-request-*) task=${old##*/.dependency-request-}; task=${task%.failed} ;;
      */.pause-retries-*) task=${old##*/.pause-retries-} ;;
      *) task=${old##*/.pause-legacy-checked-} ;;
    esac
    [ -f "$STATE/$task.meta" ] || rm -f -- "$old" || return 1
  done
  watcher_state_sweep || triage_log "state residue sweep deferred"
}

# A completed worker normally closes after its turn finishes. A ship that
# declared done and is in the local base can close with an opaque Codex turn.
# Teardown remains the authority for preservation and landed-work safety.
# Integration and closing are reconciled separately. An unintegrated ship stays
# open; a previously parked done task closes once its content lands. A done
# worker kept open for another reason is explained once per reason.
# Automatic parking requires both an idle turn and a verified process scope.
worker_wait_park() {  # <task> <current-status-line> [observed launch generation] [cause]
  local task=$1 last=$2 generation=${3:-} cause=${4:-} job phase job_live=0 reviewed=''
  # The pause owner checkpoints covered tasks. Exempt tasks follow the
  # ordinary lifecycle and can still receive directed work after parking.
  fm_general_pause_applies "$STATE" "$task" && return 0
  task_lifecycle_busy "$task" && return 0
  [ ! -e "$STATE/$task.relay-ready" ] || return 0
  pause_operation_running "$STATE/.watch-pause-$task.lock" && return 0
  phase=$(fm_meta_get "$STATE/$task.parked" park_phase)
  # A stopping receipt is already past admission. Its wait or job may have
  # ended while the agent was stopping, so let control reconcile the endpoint.
  if [ "$phase" != stopping ]; then
    if [ "$cause" != codex-weekly-quota ] && ! status_worker_wait_can_park "$STATE/$task.status" "$last" 1; then
      reviewed=$(reviewed_idle_revision "$task") || return 0
    fi
    case "$last" in *'[wait-pid='*) return 0 ;; esac
    for job in "$STATE/$task.jobs"/*.json; do
      [ -f "$job" ] || continue
      # Control rechecks the whole set under the park lock.
      status_is_own_job_wait "$last" && break
      if fm_wait_job_declared "$last" "$job"; then
        if [ "$cause" != codex-weekly-quota ]; then
          # A queued job needs its worker to remain eligible for dispatch.
          jq -e '.state == "running"' "$job" >/dev/null 2>&1 || return 0
          job_live=1
        fi
        continue
      fi
      fm_task_job_parks_beside "$last" "$job" && continue
      fm_task_job_quiescent "$job" || return 0
    done
    case "$last" in
      *'[wait-job='*) [ "$cause" = codex-weekly-quota ] || [ "$job_live" = 1 ] || return 0 ;;
    esac
  fi
  # A stop or backend close can take longer than a worker observation lasts.
  # Keep the lifecycle attempt under the per-task pause owner, off the sweep.
  if [ -n "${WORKER_COMPLETION_OWNER:-}" ]; then
    pause_operation_start "$task" '' worker_wait_park_run "$last" "$generation" "$cause" "$reviewed"
  else
    worker_wait_park_run "$task" "$last" "$generation" "$cause" "$reviewed"
  fi
}

worker_wait_park_run() {  # <task> <status-line> <generation> <cause> <reviewed-revision>
  local task=$1 last=$2 generation=$3 cause=$4 reviewed=$5 output rc=0 wait_job=''
  if [ -n "${WORKER_COMPLETION_OWNER:-}" ]; then
    worker_completion_owner_current &&
      fm_backlog_meta_spawn_gen_optional "$STATE/$task.meta" "$STATE" &&
      [ "$FM_BACKLOG_META_SPAWN_GEN" = "$generation" ] || return 0
  fi
  if [ "$(fm_meta_get "$STATE/$task.parked" park_phase)" != stopping ]; then
    fm_run_timed 10 python3 "$SCRIPT_DIR/fm-worker-processes.py" park-safe "$STATE/$task.meta" || rc=$?
    case "$rc" in
      0) ;;
      2|124)
        fm_obligation_observe "park-$task" park-unverified "$generation:scope" \
          "worker $task has a declared wait but its process scope cannot be verified" "" "$task"
        return ;;
      *)
        worker_kept_open_record "$task" 'processes beyond the agent are still running'
        return 0 ;;
    esac
  fi
  # The per-task owner keeps this off the sweep. A whole-command timer here
  # would interrupt control after it has durably committed to stopping.
  if [ -z "$cause" ] && { status_is_own_job_wait "$last" || [[ "$last" == *'[wait-job='* ]]; }; then
    wait_job=$last
  fi
  output=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_PARK_WAIT_JOB="$wait_job" FM_PARK_WATCH_PID="${WORKER_COMPLETION_OWNER:-}" FM_PARK_WATCH_IDENTITY="${WORKER_COMPLETION_OWNER_IDENTITY:-}" FM_PARK_WATCH_GEN="$generation" \
    FM_PARK_REVIEWED_IDLE="$reviewed" FM_PARK_CODEX_WEEKLY="$cause" \
    bash "$SCRIPT_DIR/fm-control.sh" "$task" park --when-idle 2>&1) || rc=$?
  if [ "$rc" = 0 ]; then
    fm_obligation_clear "park-$task" || return 1
    rm -f -- "$STATE/.worker-kept-$task"
    watch_info_record completion "worker parked while waiting: $task; $last"
  elif [ "$rc" != 75 ]; then
    # Keep the screen captured by the control tool private. The owner needs
    # the refusal, not the text an operator might have left in the pane.
    output=$(printf '%s\n' "$output" | awk '/^error:/ {print; exit}' | cut -c1-240)
    fm_obligation_observe "park-$task" park-refused "${generation:-}:$rc:$output" \
      "unable to park $task (exit $rc): ${output:-inspect the recorded endpoint}" "" "$task" || return 1
  fi
}

worker_owns_waiting_job() {  # <task> <kind>
  local current file="$STATE/$1.status"
  [ -d "${file%.status}.jobs" ] || return 1
  status_current_line "$file" "$2" current
  status_worker_park_line "$file" "$current" current
  status_is_own_job_wait "$current"
}

codex_weekly_worker() {  # <task-meta>; scope is this home's native Codex workers
  local harness remote kind
  [ -f "$1" ] && [ ! -L "$1" ] || return 1
  fm_meta_get "$1" harness harness
  [ "$(fm_control_harness_family "$harness")" = codex ] || return 1
  fm_meta_get "$1" kind kind
  case "$kind" in ship|scout|host) ;; *) return 1 ;; esac
  fm_meta_get "$1" remote_host remote
  [ -z "$remote" ]
}

# Run only under the background completion pass's lock. Claim the cadence
# before invoking the provider, including on timeouts and watcher handovers.
codex_weekly_refresh() {
  local now snapshot sample verdict balance stamp observed meta episode=0 last=unknown
  command -v quota-axi >/dev/null 2>&1 || return 0
  now=${EPOCHSECONDS:-$(fm_platform_epoch)} || return 1
  if fm_codex_weekly_read "$STATE"; then
    [ "$((now - FM_CODEX_WEEKLY_ATTEMPT))" -ge "$FM_DISPATCH_QUOTA_RECHECK_SECONDS" ] || return 0
    episode=$FM_CODEX_WEEKLY_EPISODE last=$FM_CODEX_WEEKLY_LAST
  fi
  for meta in "$STATE"/*.meta; do
    codex_weekly_worker "$meta" && break
  done
  codex_weekly_worker "${meta:-}" || codex_primary_owner || return 0
  fm_codex_weekly_write "$STATE" "$now" unknown - 0 "$episode" "$last" || return 1
  snapshot=$(fm_run_timed 5 quota-axi --json --provider codex --no-credential-refresh \
    --max-age "${FM_DISPATCH_QUOTA_RECHECK_SECONDS}s" 2>/dev/null </dev/null) || return 0
  sample=$(fm_quota_codex_weekly_sample <<< "$snapshot") || return 0
  IFS=$'\t' read -r verdict balance stamp credits <<< "$sample"
  observed=$now
  if [ "$stamp" != - ]; then
    observed=$(python3 -c '
from datetime import datetime
import sys
stamp = datetime.fromisoformat(sys.argv[1].replace("Z", "+00:00"))
if stamp.tzinfo is None:
    sys.exit(1)
print(int(stamp.timestamp()))
' "$stamp" 2>/dev/null) || return 0
  fi
  if [[ "${credits:-}" =~ ^[0-9]{1,12}$ ]]; then
    printf '%s %s\n' "$observed" "$credits" > "$STATE/.codex-credits.tmp" &&
      mv -f "$STATE/.codex-credits.tmp" "$STATE/.codex-credits"
  fi
  if [ "$verdict" = low ] && [ "$last" != low ]; then episode=$now; fi
  fm_codex_weekly_write "$STATE" "$now" "$verdict" "$balance" "$observed" "$episode" "$verdict"
}

codex_weekly_notice() {  # <quiet|park|resume> <episode> <balance> <affected tasks>
  local action=$1 episode=$2 balance=$3 tasks=$4 key marker previous='' reason notice rc=0 sent=0
  local serial=0
  local language=${FM_LANGUAGE:-} command_file=${FM_NOTIFICATION_COMMAND_FILE:-$CONFIG/notification-command.json}
  marker="$STATE/.codex-weekly-notice-$action"
  key="codex-weekly-quota:$action:$episode"
  if [ -z "$language" ] && [ -f "$CONFIG/language" ]; then IFS= read -r language < "$CONFIG/language" || :; fi
  case "$action:${language%%[-_]*}" in
    quiet:*) notice=$(fm_quota_floor_notice_text "$balance" "$language") ;;
    park:[eE][sS]) notice="Cuota semanal de Codex al $balance %. Empezó el estacionamiento al terminar el turno de estos workers: $tasks." ;;
    resume:[eE][sS]) notice="Cuota semanal de Codex al $balance %. Empezó la reanudación de estos workers según capacidad y orden del backlog: $tasks." ;;
    park:*) notice="Codex weekly balance is $balance%. Workers parking after their turns: $tasks." ;;
    resume:*) notice="Codex weekly balance is $balance%. Workers resuming by backlog order and capacity: $tasks." ;;
  esac
  reason="check: $notice"
  if [ "$action" = quiet ] || [ ! -f "$command_file" ]; then
    case "${language%%[-_]*}" in
      [eE][sS]) reason="$reason Informa al capitán." ;;
      *) reason="$reason Tell the captain." ;;
    esac
  fi
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
  if [ "$action" = quiet ]; then
    if ! fm_quota_floor_quiet "$STATE" || [ "$FM_CODEX_WEEKLY_EPISODE" != "$episode" ]; then
      fm_lock_release "$FM_WAKE_QUEUE_LOCK"
      return 0
    fi
    { IFS= read -r previous && IFS= read -r serial; } 2>/dev/null < "$marker" || serial=0
    [[ "$serial" =~ ^[0-9]{1,11}$ ]] || serial=0
    # An episode-only receipt can hide a lapsed order or a notice that had
    # no adapter. Reissue it once under the new transition record.
    if [ "$serial" = 0 ] && { [ ! -f "$command_file" ] ||
      { [ -f "$STATE/.quota-floor-order" ] &&
        [ "$(head -n 1 "$STATE/.quota-floor-order")" = "$episode" ]; }; }; then previous=0; fi
    serial=$((10#$serial + 1))
    key="$key:$serial"
  else
    { IFS= read -r previous < "$marker"; } 2>/dev/null || :
  fi
  if [[ ! "$previous" =~ ^[0-9]{1,11}$ ]] || [ "$previous" -lt "$episode" ]; then
    if fm_wake_queued_keys_locked check | grep -Fxq -- "$key" ||
      { [ "$action" = quiet ] && [ -f "$command_file" ] && [ ! -e "$CONFIG/local-operation" ] &&
        python3 "$SCRIPT_DIR/fm-notify.py" --home "$FM_HOME" --command-file "$command_file" \
          --event "codex-weekly-quota-$action" --text "${notice:0:240}" >/dev/null 2>&1; } ||
      fm_wake_append_locked check "$key" "$reason"; then
      if [ "$action" = quiet ]; then
        if fm_quota_floor_mark_locked "$STATE" "$episode" "$serial"; then sent=1; else rc=1; fi
      elif printf '%s\n' "$episode" > "$marker"; then sent=1; else rc=1; fi
    else
      rc=1
    fi
  fi
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  if [ "$action" != quiet ] && [ "$sent" = 1 ] && [ -f "$command_file" ]; then
    python3 "$SCRIPT_DIR/fm-notify.py" --home "$FM_HOME" --command-file "$command_file" \
      --event "codex-weekly-quota-$action" --text "${notice:0:240}" >/dev/null 2>&1 ||
      triage_log "optional Codex weekly quota notice could not be delivered ($action)"
  fi
  return "$rc"
}

# A Codex worker can keep one turn open for hours, and parking waits for an
# idle agent. At the floor its turn is interrupted, at most every ten minutes,
# so the next pass parks it with its work and native chat for the reset.
codex_weekly_interrupt() {  # <task> <activity>
  local task=$1 marker="$STATE/.codex-weekly-interrupt-$1" episode='' at=0 now
  [ "${2%% *}" = busy ] || return 0
  fm_quota_floor_quiet "$STATE" || return 0
  now=${EPOCHSECONDS:-$(fm_platform_epoch)} || return 1
  { read -r episode at < "$marker"; } 2>/dev/null || :
  [[ "$at" =~ ^[0-9]{1,11}$ ]] || at=0
  [ "$episode" != "$FM_CODEX_WEEKLY_EPISODE" ] || [ "$((now - at))" -ge 600 ] || return 0
  printf '%s %s\n' "$FM_CODEX_WEEKLY_EPISODE" "$now" > "$marker" || return 1
  if FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    bash "$SCRIPT_DIR/fm-control.sh" "$task" interrupt >/dev/null 2>&1; then
    triage_log "Codex weekly floor: interrupted $task in its turn so it parks"
  else
    triage_log "Codex weekly floor: could not interrupt $task; retrying in ten minutes"
  fi
}

# A valid order can lapse without changing the weekly episode.
codex_weekly_quiet_notice() {
  if ! fm_quota_floor_quiet "$STATE"; then
    [ -f "$STATE/.codex-weekly-notice-quiet" ] || return 0
    fm_quota_floor_rearm "$STATE"
    return $?
  fi
  codex_weekly_notice quiet "$FM_CODEX_WEEKLY_EPISODE" "$FM_CODEX_WEEKLY_BALANCE" ''
}

codex_weekly_park_notice() {  # <parked-record>
  local receipt=$1 meta task cause episode balance previous='' tasks=''
  fm_meta_get "$receipt" park_cause cause
  [ "$cause" = codex-weekly-quota ] || return 0
  fm_meta_get "$receipt" park_quota_episode episode
  fm_meta_get "$receipt" park_quota_balance balance
  [[ "$episode" =~ ^[0-9]{1,11}$ ]] && [ -n "$balance" ] || return 0
  { IFS= read -r previous < "$STATE/.codex-weekly-notice-park"; } 2>/dev/null || :
  if [[ "$previous" =~ ^[0-9]{1,11}$ ]] && [ "$previous" -ge "$episode" ]; then return 0; fi
  for meta in "$STATE"/*.meta; do
    codex_weekly_worker "$meta" || continue
    task=${meta##*/}; task=${task%.meta}
    watch_task_finished "$task" && continue
    [ ! -f "$STATE/$task.parked" ] ||
      [ "$(fm_meta_get "$STATE/$task.parked" park_quota_episode)" = "$episode" ] || continue
    tasks="${tasks:+$tasks, }$task"
  done
  codex_weekly_notice park "$episode" "$balance" "$tasks"
}

# Firstmate was handed this exact completed turn for review (codex_idle_review)
# and the worker has stayed idle since. Activities it left open, or a last
# line that still says working, are not running work, so after
# FM_REVIEWED_IDLE_PARK_SECS the pane is released; a steer resumes the task.
reviewed_idle_revision() {  # <task>
  local receipt="$STATE/.idle-reviewed-$1" revision
  [ -s "$receipt" ] && [ "$(age_of "$receipt")" -ge "${FM_REVIEWED_IDLE_PARK_SECS:-600}" ] || return 1
  revision=$(python3 "$SCRIPT_DIR/fm-worker-message.py" idle-revision "$STATE" "$1" 2>/dev/null) || return 1
  [ "$revision" = "$(cat "$receipt")" ] || return 1
  printf '%s\n' "$revision"
}

worker_completion_owner_current() {
  local owner='' current_identity
  { IFS= read -r owner < "$WATCH_LOCK/pid"; } 2>/dev/null || [ -n "$owner" ] || return 1
  [ "$owner" = "$WORKER_COMPLETION_OWNER" ] &&
    fm_pid_alive "$WORKER_COMPLETION_OWNER" &&
    { [ -z "$WORKER_COMPLETION_OWNER_IDENTITY" ] ||
      { fm_pid_identity "$WORKER_COMPLETION_OWNER" current_identity 2>/dev/null &&
        [ "$current_identity" = "$WORKER_COMPLETION_OWNER_IDENTITY" ]; }; }
}

# Record the primary's live observation of its own Herdr worker. A backend
# error is unknown; a parked record alone is never a pane-absence receipt.
worker_review_herdr_pane() {
  local task=$1 meta=$2 generation=$3 current=$4 folder="$STATE/worker-inventory"
  local presence=unknown target='' temporary sample terminal=- previous='' worktree observed=''
  local backend remote_host sampled_at
  fm_meta_get "$meta" backend backend
  [ "$backend" = herdr ] || return 0
  fm_meta_get "$meta" remote_host remote_host
  [ -z "$remote_host" ] || return 0
  # A parked launch whose pane this generation already saw gone stays gone: a
  # resume starts a new generation. Carry that absence forward rather than ask
  # Herdr again; with about 60 parked workers those queries took some 20 s of
  # every pass.
  if [ -n "$generation" ] && [ -f "$folder/$task" ] && [ ! -L "$folder/$task" ] &&
    IFS=$'\t' read -r _ sample target presence _ terminal < "$folder/$task" &&
    [ "$sample" = "$generation" ] && [ "$presence" = dead ] && fm_task_parking_confirmed "$STATE/$task.parked"; then
    :
  elif presence=unknown target='' terminal=- && fm_backend_validate_task_endpoint "$meta" "$task" >/dev/null 2>&1; then
    target=$FM_BACKEND_VALIDATED_TARGET
    if fm_backend_source herdr && fm_backend_herdr_target_observable "$target"; then
      worktree=$(fm_backend_meta_exact_value "$meta" worktree) || worktree=
      # An empty path would resolve to this process's own directory.
      [ -z "$worktree" ] || worktree=$(CDPATH='' cd -- "$worktree" 2>/dev/null && pwd -P) || worktree=
      # A missing or returned worktree cannot vouch for a present pane, which
      # then stays unknown, but the pane's absence needs no worktree.
      if sample=$(fm_backend_herdr_worker_pane_sample "$FM_BACKEND_HERDR_SESSION" "$FM_BACKEND_HERDR_PANE" "$worktree"); then
        IFS=$'\t' read -r presence terminal observed <<< "$sample"
      fi
    fi
  fi
  worker_completion_owner_current || return 1
  fm_backlog_meta_spawn_gen_optional "$meta" "$STATE" && [ "$FM_BACKLOG_META_SPAWN_GEN" = "$generation" ] || return 1
  [ ! -L "$folder" ] || return 1
  [ -d "$folder" ] || mkdir -p "$folder" || return 1
  if [ -n "$generation" ] && [ -f "$folder/$task" ] && [ ! -L "$folder/$task" ]; then
    previous=$(awk -F '\t' -v gen="$generation" -v target="$target" \
      '$2 == gen && $3 == target && (NF == 6 || (NF == 7 && ($4 == "cwd-mismatch" || $4 == "reused"))) &&
       $6 ~ /^[a-zA-Z0-9_.:-]+$/ && $6 != "-" {print $6}' "$folder/$task") || return 1
  fi
  if [ -n "$previous" ]; then
    if [ "$presence" = present ] && [ "$terminal" != "$previous" ]; then
      observed=$terminal
      presence=reused
    fi
    # An interim absence or error does not erase the terminal already bound
    # to this launch generation.
    terminal=$previous
  fi
  # Field six is the original binding. An optional seventh field is only
  # evidence for review, never authority to adopt, steer or close a pane.
  if [[ "$presence" = cwd-mismatch || "$presence" = reused ]] &&
    [[ "$observed" =~ ^[a-zA-Z0-9_.:-]+$ ]] && [ "$observed" != - ]; then
    observed=$'\t'$observed
  else
    observed=''
  fi
  temporary=$(mktemp "$folder/.sample.XXXXXX") || return 1
  if ! fm_epoch_seconds_to sampled_at ||
    ! printf '%s\t%s\t%s\t%s\t%s\t%s%s\n' "$sampled_at" "$generation" "$target" "$presence" "$current" "$terminal" "$observed" > "$temporary" ||
    ! _fm_atomic_replace "$temporary" "$folder/$task"; then
    rm -f -- "$temporary"
    return 1
  fi
  if fm_task_parking_confirmed "$STATE/$task.parked" && [ "$presence" = present ]; then
    fm_obligation_observe "parked-pane-$task" parked-pane "$generation:$target" \
      "the parked worker $task still has its recorded Herdr pane $target; reconcile the current owner and pending work" || return 1
  elif [ "$presence" != unknown ] && [ "$presence" != cwd-mismatch ]; then
    fm_obligation_clear "parked-pane-$task" || return 1
  fi
}

# A parked worker with a current, already observed absence has nothing to
# republish. Read the old receipt in place. It never authorizes a live
# action, and this path never refreshes its timestamp or clears an alert.
worker_parked_inventory_current() {  # <task> <meta> <now>
  local task=$1 meta=$2 now=$3 source entry="$STATE/worker-inventory/$1"
  local when launch endpoint presence verb terminal extra line field gen target
  [ -f "$entry" ] && [ ! -L "$entry" ] && [ ! -L "$STATE/worker-inventory" ] || return 1
  for source in "$meta" "$STATE/$task.parked" "$STATE/$task.status"; do
    [ -f "$source" ] && [ -r "$source" ] && [ ! -L "$source" ] && [ "$entry" -nt "$source" ] || return 1
  done
  for source in "$STATE/.obligation-parked-pane-$task" "$STATE/.deadline-pending-parked-pane-$task" \
    "$STATE/.control-$task.lock" "$STATE/.spawn-$task.lock"; do
    [ ! -e "$source" ] && [ ! -L "$source" ] || return 1
  done
  {
    IFS= read -r line || return 1
    if IFS= read -r extra || [ -n "$extra" ]; then return 1; fi
  } 2>/dev/null < "$entry" || return 1
  IFS=$'\t' read -r when launch endpoint presence verb terminal extra <<< "$line"
  [[ "$when" =~ ^[1-9][0-9]{0,11}$ && "$now" =~ ^[1-9][0-9]{0,11}$ ]] || return 1
  # Readers require observations within 900 s. Recheck after the first
  # third of that window, leaving time for a slow pass or owner turnover.
  [ "$when" -le "$now" ] && [ $((now - when)) -lt 300 ] || return 1
  [ "$presence" = dead ] && [ -n "$launch" ] && [ -n "$endpoint" ] &&
    [ -n "$verb" ] && [[ $terminal =~ ^[a-zA-Z0-9_.:-]+$ ]] &&
    [ "$line" = "$when"$'\t'"$launch"$'\t'"$endpoint"$'\t'dead$'\t'"$verb"$'\t'"$terminal" ] || return 1
  for source in "$meta" "$STATE/$task.parked"; do
    gen='' target=''
    while IFS= read -r field || [ -n "$field" ]; do
      case "$field" in
        spawn_gen=*) [ -z "$gen" ] && [ "$field" = "spawn_gen=$launch" ] || return 1; gen=matched ;;
        window=*) [ -z "$target" ] && [ "$field" = "window=$endpoint" ] || return 1; target=matched ;;
      esac
    done 2>/dev/null < "$source" || return 1
    [ -n "$gen" ] && [ -n "$target" ] || return 1
  done
  fm_task_parking_confirmed "$STATE/$task.parked"
}

# Pane evidence has a freshness deadline even when a completion owns its
# lifecycle lock for a long teardown. This producer only observes workers.
# A replacement watcher can continue the rotation after the last sample.
worker_inventory_tick() {
  local WORKER_COMPLETION_OWNER=$WATCHER_STAGE_OWNER WORKER_COMPLETION_OWNER_IDENTITY=$FM_WATCH_DELIVERY_IDENTITY
  local meta task kind backend remote_host generation last verb previous='' first=0 i count
  local cursor="$STATE/.watch-worker-inventory.cursor" inventory_now
  fm_epoch_seconds_to inventory_now || inventory_now=0
  local -a roster
  # shellcheck source=/dev/null # Canonical lint root.
  . "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
  roster=("$STATE"/*.meta)
  count=${#roster[@]}
  if [ -f "$cursor" ] && [ ! -L "$cursor" ]; then
    IFS= read -r previous < "$cursor" || :
    for ((i=0; i<count; i++)); do
      if [[ "${roster[i]##*/}" > "$previous" ]]; then first=$i; break; fi
    done
  fi
  for ((i=0; i<count; i++)); do
    meta=${roster[(first+i)%count]}
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    fm_meta_get "$meta" backend backend
    [ "$backend" = herdr ] || continue
    fm_meta_get "$meta" remote_host remote_host
    [ -z "$remote_host" ] || continue
    fm_meta_get "$meta" kind kind
    case "$kind" in host|scout|ship) ;; *) continue ;; esac
    task=${meta##*/}; task=${task%.meta}
    if worker_parked_inventory_current "$task" "$meta" "$inventory_now"; then continue; fi
    worker_completion_owner_current || return 0
    fm_backlog_meta_spawn_gen_optional "$meta" "$STATE" || continue
    generation=$FM_BACKLOG_META_SPAWN_GEN
    status_current_line "$STATE/$task.status" "$kind" last
    status_line_verb "$last" verb
    worker_review_herdr_pane "$task" "$meta" "$generation" "$verb" || continue
    watcher_write_memo "$cursor" "${meta##*/}"
  done
  worker_completion_owner_current || return 0
  watcher_write_memo "$STATE/.watch-worker-inventory.done" "$WORKER_COMPLETION_OWNER"
}

# A worker whose record changed after its own last visit (a result, a turn
# end, a park) is visited first, so a finished worker no longer waits behind a
# whole rotation of slower checks, up to ten minutes under load, to release
# its pane. Each visit is stamped per worker: the watcher hands over every
# minute or two and cuts the pass short, and a single pass-wide mark then
# dropped the priority of changed workers the cut pass never reached (24
# minutes for one worker on 8 Dec). Sets WORKER_COMPLETION_ORDER to the
# caller's roster from index <first>, changed workers first, and
# WORKER_COMPLETION_CHANGED to their count.
worker_completion_order() {  # <first>
  local first=$1 folder="$STATE/worker-visited" stamp meta task offset count=${#roster[@]}
  local -a later=()
  WORKER_COMPLETION_ORDER=()
  WORKER_COMPLETION_CHANGED=0
  for ((offset=0; offset<count; offset++)); do
    meta=${roster[(first+offset)%count]}
    task=${meta##*/}; task=${task%.meta}
    stamp="$folder/$task"
    if [ ! -f "$stamp" ] || [ "$meta" -nt "$stamp" ] || [ "$STATE/$task.status" -nt "$stamp" ] ||
      [ "$STATE/$task.turn-ended" -nt "$stamp" ] || [ "$STATE/$task.parked" -nt "$stamp" ]; then
      WORKER_COMPLETION_ORDER+=("$meta")
    else
      later+=("$meta")
    fi
  done
  WORKER_COMPLETION_CHANGED=${#WORKER_COMPLETION_ORDER[@]}
  WORKER_COMPLETION_ORDER+=(${later[@]+"${later[@]}"})
  for stamp in "$folder"/*; do
    [ ! -f "$stamp" ] || [ -e "$STATE/${stamp##*/}.meta" ] || rm -f -- "$stamp"
  done
}

# A close deferred because this watcher ended while it ran goes first to the
# next watcher. On 10 Dec a finished worker kept its pane for over an hour:
# each watcher lived a minute or two, the close took half of that, and every
# retry waited a whole rotation, to land again near the end of a cycle.
worker_completion_revisit_first() {  # <meta> <task>
  local entry previous='' temporary
  for entry in "${roster[@]}"; do
    [ "$entry" != "$1" ] || break
    previous=${entry##*/}
  done
  temporary=$(mktemp "$STATE/.worker-pass.XXXXXX") || return 1
  if ! printf '%s\n' "$previous" > "$temporary" ||
    ! _fm_atomic_replace "$temporary" "$STATE/.watch-worker-completion.cursor"; then
    rm -f -- "$temporary"
    return 1
  fi
  rm -f -- "$STATE/worker-visited/$2"
}

worker_completion_visit_stamp() {  # <task>
  [ -d "$STATE/worker-visited" ] || mkdir -p "$STATE/worker-visited" || return 0
  printf '%s\n' "${EPOCHSECONDS:-0}" > "$STATE/worker-visited/$1" 2>/dev/null || :
}

worker_idle_record() {  # <marker> <meta> <now>
  local marker=$1 meta=$2 since=$3 previous='' generation='' target='' old_generation='' old_target='' receipt
  fm_meta_get "$meta" spawn_gen generation
  fm_meta_get "$meta" window target
  if [ -f "$marker" ]; then
    IFS=$'\t' read -r previous old_generation old_target < "$marker" || :
    [ -n "$previous" ] && [ "$old_generation" = "$generation" ] && [ "$old_target" = "$target" ] && return 0
    # Empty legacy markers already carry the start in their mtime. Preserve
    # their reminder schedule when adding an identity and an episode start.
    if [ ! -s "$marker" ]; then since=$(stat_mtime "$marker") || return 1; fi
  fi
  receipt=$(mktemp "$STATE/.worker-idle.XXXXXX") || return 1
  if ! printf '%s\t%s\t%s\n' "$since" "$generation" "$target" > "$receipt" ||
    { [ ! -s "$marker" ] && [ -f "$marker" ] && ! touch -r "$marker" "$receipt"; } ||
    ! _fm_atomic_replace "$receipt" "$marker"; then
    rm -f -- "$receipt"
    return 1
  fi
}

# A refused automatic close stands until something it was decided on changes.
# The refusals come from the task's own records: a scout's follow-up inventory
# in its metadata, an unread steer, its status or park record, its data. On
# 8 Dec eight finished scouts without an inventory, the oldest refused since
# 26 Nov, each ran a full teardown every check interval, a fifth of the
# processes the machine started. Inputs outside these records, such as the
# backlog and the worktree, are rechecked at FM_WORKER_CLOSE_REFUSED_RECHECK.
worker_close_refusal_stands() {  # <task> <marker> <marker-age>
  local task=$1 marker=$2 data=${FM_DATA_OVERRIDE:-$FM_HOME/data} recorded='' input
  [ -s "$marker" ] && IFS= read -r recorded < "$marker" && [ "$recorded" = refused ] || return 1
  [ "$3" -lt "${FM_WORKER_CLOSE_REFUSED_RECHECK:-3600}" ] || return 1
  for input in "$STATE/$task.meta" "$STATE/$task.status" "$STATE/$task.parked" \
    "$STATE/$task.inbox" "$data/$task"; do
    [ ! "$input" -nt "$marker" ] || return 1
  done
}

worker_report_turn_failure() (  # <task> <occurrence> <class> <message>
  local task=$1 occurrence=$2 category=$3 message=$4 previous='' prior_class='' reason
  local marker="$STATE/.worker-error-$1" key="worker-error:$1:$2"
  [ "${occurrence%%:*}" = "$(fm_busy_current_gen "$STATE" "$task")" ] || return 0
  [ -z "${WORKER_COMPLETION_OWNER:-}" ] || worker_completion_owner_current || return 0
  { IFS=$'\t' read -r previous prior_class < "$marker"; } 2>/dev/null || :
  [ "$occurrence:$category" != "$previous:$prior_class" ] || return 0
  message=$(printf '%s\n' "$message" | python3 "$SCRIPT_DIR/fm-redact-log.py") || return 1
  reason="check: worker $task ended its Codex turn with $category: $message"
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || return 1
  trap 'fm_lock_release "$FM_WAKE_QUEUE_LOCK"' EXIT
  [ "${occurrence%%:*}" = "$(fm_busy_current_gen "$STATE" "$task")" ] || return 0
  { IFS=$'\t' read -r previous prior_class < "$marker"; } 2>/dev/null || :
  if [ "$occurrence" = "$previous" ] &&
    { [ "$category" = "$prior_class" ] || [ "$category" = systemError ]; }; then return 0; fi
  if ! fm_wake_queued_carries_locked check "$key" "$reason"; then
    fm_wake_append_locked check "$key" "$reason" || return 1
  fi
  fm_primary_wake_record "$marker" "$occurrence" "$category" || return 1
  fm_lock_release "$FM_WAKE_QUEUE_LOCK" || return 1
  trap - EXIT
  wake "$reason"
)

# A resolution ends a step, not necessarily the assignment. A past watcher
# could park the worker before a relay started, leaving no retry or live
# generation. Return that decision once to the primary without launching work.
worker_parked_step_review() {  # <task> <parked generation> <declaration> [action without current ownership]
  local task=$1 generation=$2 last=$3 action=${4:-} cause saved_wait current hold_rc=0 stamp declared action_rc=0
  local parked="$STATE/$1.parked" key="review-park-$2"
  local reason='Unfinished assignment parked after resolving a step. Check the current launch, handoff note and work controls. Resume via native admission if eligible or record the actual owner and next trigger. Preserve existing results. Verify useful work before closing this action.'
  [[ "$generation" =~ ^[A-Za-z0-9._-]+$ ]] || return 0
  if [ -n "$action" ]; then
    _fm_status_at_epoch "$last" stamp || return 0
    key="review-stale-action-$stamp"
    reason="Parked wait for ${action:0:96} has no current action or matching receipt. Verify the wait. Deliver existing evidence or assign a live prerequisite. Preserve completed work and verify the disposition."
  fi
  [ ! -f "$STATE/primary-actions/$task/.check-published-$key" ] || return 0
  fm_meta_get "$parked" park_cause cause
  [ -z "$cause" ] || return 0
  fm_meta_get "$parked" park_wait saved_wait
  [ "$saved_wait" = "$last" ] || return 0
  fm_primary_action_held "$task" && return 0
  status_declared_wait_line "$STATE/$task.status" declared
  if [ -n "$action" ]; then
    [ "$declared" = "$last" ] || return 0
    pause_operation_running "$STATE/.primary-action-$task-$action.lock" && return 0
    pause_primary_action_ready "$task" "$last" "$action" || action_rc=$?
    [ "$action_rc" = 2 ] || return 0
  else
    [ -z "$declared" ] || return 0
  fi
  pause_backlog_hold "$task" || hold_rc=$?
  [ "$hold_rc" = 1 ] || return 0
  task_lifecycle_busy "$task" && return 0
  fm_meta_get "$STATE/$task.meta" spawn_gen current
  [ "$current" = "$generation" ] && fm_task_parking_confirmed "$parked" || return 0
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-primary-action.sh" open "$task" "$key" "$reason" --require-check
}

# A watcher can retire before its completion pass gets through a large
# roster. Only the pass holding the independent completion lock may save
# these read-only results. Its successor rechecks every fingerprint and
# deadline. Never extend a previous visit or publish a full-pass receipt.
worker_completion_save_visits() {  # <first unvisited index>
  local index item pending holder='' scan_prior scan_sig
  [ -n "${WORKER_COMPLETION_RUN_PID:-}" ] && [ -n "${watch_scan_completed:-}" ] || return 0
  [ "${WORKER_COMPLETION_LOCK:-}" = "$STATE/.watch-worker-completion.lock" ] || return 0
  fm_lock_read_value holder "$WORKER_COMPLETION_LOCK/pid" || return 0
  [ "$holder" = "$WORKER_COMPLETION_RUN_PID" ] || return 0
  for ((index=$1; index<${#WORKER_COMPLETION_ORDER[@]}; index++)); do
    item=${WORKER_COMPLETION_ORDER[index]}
    pending=${item##*/}; pending=${pending%.meta}
    watcher_scan_lookup "$pending"
    [ -z "$scan_prior" ] || watch_scan_completed+="$pending"$'\t'"$scan_prior"$'\n'
  done
  watcher_scan_record completion
}

worker_completion_tick() {
  local meta task kind last declared activity pending project wt base overlay ref integrated output rc marker reason kept finished landed parked request generation data=${FM_DATA_OVERRIDE:-$FM_HOME/data} boards='' boards_state='' board report age
  local last_verb declared_verb park_phase wait_line own_open close_started
  local observation failure error_class error_message
  local watch_scan_rows watch_scan_completed='' scan_sig scan_prior completion_now completion_due receipt_gen
  local sample_time sample_gen sample_target sample_presence completion_wait completion_until completion_target completion_remote
  local cursor="$STATE/.watch-worker-completion.cursor" previous='' index first=0 offset temporary
  local -a teardown_args roster
  # shellcheck source=bin/fm-local-branch-lib.sh
  . "$SCRIPT_DIR/fm-local-branch-lib.sh"
  # shellcheck source=bin/fm-control-lib.sh
  . "$SCRIPT_DIR/fm-control-lib.sh"
  # shellcheck source=bin/fm-tangle-lib.sh
  . "$SCRIPT_DIR/fm-tangle-lib.sh"
  # shellcheck source=/dev/null # Canonical lint root.
  . "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
  if fm_general_pause_unsettled "$STATE"; then
    FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
      bash "$SCRIPT_DIR/fm-pause-general.sh" --settle || triage_log "general pause incomplete; retrying on next tick"
  fi
  roster=("$STATE"/*.meta)
  [ -n "${roster[0]:-}" ] || return 0
  fm_epoch_seconds_to completion_now || completion_now=0
  watcher_scan_inputs completion "$completion_now"
  if [ -n "${WORKER_COMPLETION_OWNER:-}" ] && [ -f "$cursor" ]; then
    IFS= read -r previous < "$cursor" || :
    for ((index=0; index<${#roster[@]}; index++)); do
      if [[ "${roster[index]##*/}" > "$previous" ]]; then first=$index; break; fi
    done
  fi
  worker_completion_order "$first"
  for ((offset=0; offset<${#WORKER_COMPLETION_ORDER[@]}; offset++)); do
    meta=${WORKER_COMPLETION_ORDER[offset]}
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    task=${meta##*/}; task=${task%.meta}
    watcher_scan_lookup "$task"
    if [ -n "$scan_prior" ]; then
      watch_scan_completed+="$task"$'\t'"$scan_prior"$'\n'
      continue
    fi
    if [ -n "${WORKER_COMPLETION_OWNER:-}" ]; then
      if ! worker_completion_owner_current; then
        worker_completion_save_visits "$offset"
        return 0
      fi
      if [ -n "${WORKER_COMPLETION_RUN_PID:-}" ] && [ "$SECONDS" -ge "$WORKER_COMPLETION_PROGRESS_AT" ]; then
        watcher_write_memo "$STATE/.watch-worker-completion.progress" "$WORKER_COMPLETION_RUN_PID"
        WORKER_COMPLETION_PROGRESS_AT=$((SECONDS + 15))
      fi
      # A new watcher resumes after the last visited worker if the old one
      # retired during a slow control operation. Workers visited ahead of
      # the rotation leave its place unchanged.
      if [ "$offset" -ge "$WORKER_COMPLETION_CHANGED" ]; then
        temporary=$(mktemp "$STATE/.worker-pass.XXXXXX") || return 1
        if ! printf '%s\n' "${meta##*/}" > "$temporary" || ! _fm_atomic_replace "$temporary" "$cursor"; then
          rm -f -- "$temporary"
          return 1
        fi
      fi
      fm_backlog_meta_spawn_gen_optional "$meta" "$STATE" || continue
      generation=$FM_BACKLOG_META_SPAWN_GEN
    else
      watcher_poll_progress
    fi
    task=${meta##*/}; task=${task%.meta}
    worker_completion_visit_stamp "$task"
    # Values are read in place: this visits every worker record on every
    # pass, and each command substitution forks the whole watcher.
    fm_meta_get "$meta" kind kind
    case "$kind" in host|scout|ship) ;; *) continue ;; esac
    task=${meta##*/}; task=${task%.meta}
    status_current_line "$STATE/$task.status" "$kind" last
    status_line_verb "$last" last_verb
    finished=0; [ "$last_verb" != 'done' ] || finished=1
    landed=0
    if [ "$kind" = ship ]; then
      status_last_phase_line "$STATE/$task.status" declared
      status_line_verb "$declared" declared_verb
      if [ "$declared_verb" = 'done' ]; then
        fm_meta_get "$meta" project project; fm_meta_get "$meta" worktree wt
        fm_meta_get "$meta" base_branch base
        [ -n "$base" ] || base=$(fm_default_branch "$project")
        if fm_local_head_in_base "$wt" "$base"; then
          landed=1; finished=1; last=$declared; last_verb=$declared_verb
        fi
      fi
    fi
    if [ "$finished" = 0 ]; then
      if [ -e "$STATE/.worker-close-refused-$task" ] || [ -L "$STATE/.worker-close-refused-$task" ]; then
        rm -f -- "$STATE/.worker-close-refused-$task"
      fi
      fm_obligation_clear "close-$task" || exit 1
    fi
    parked=0
    [ ! -f "$STATE/$task.parked" ] || worker_park_receipt_retire_superseded "$task" "${generation:-}" || :
    if [ -e "$STATE/$task.parked" ]; then
      fm_meta_get "$STATE/$task.parked" park_phase park_phase
      if [ "$park_phase" = stopping ]; then
        worker_wait_park "$task" "$last" "${generation:-}"
        continue
      fi
      fm_task_parking_confirmed "$STATE/$task.parked" || continue
      codex_weekly_park_notice "$STATE/$task.parked" || return 1
      if [ "$finished" = 0 ]; then
        # A confirmed park with no terminal result can reuse this visit. A
        # stopping park, an old generation, an unverified Herdr observation,
        # or a ship whose result may land without a status change cannot.
        receipt_gen=''; fm_meta_get "$STATE/$task.parked" spawn_gen receipt_gen
        if [ "$last_verb" = resolved ]; then
          worker_parked_step_review "$task" "$receipt_gen" "$last" || return 1
        fi
        # The turn-end worker census requires observations younger than 900s.
        # Refresh before that bound even while every parked input is unchanged.
        completion_due=$((completion_now + 600))
        completion_wait=''; status_declared_wait_line "$STATE/$task.status" completion_wait
        # These conditions can change without a file change. Only the active
        # declared wait matters; resolved historical waits must not block reuse.
        case "$completion_wait" in
          *'[wait-pid='*|*[Ll][Oo][Aa][Dd]1*) completion_due=0 ;;
        esac
        if [ -n "$completion_wait" ] && status_paused_until "$completion_wait" completion_until; then
          [ "$completion_until" -gt "$completion_now" ] || completion_due=0
          [ "$completion_until" -ge "$completion_due" ] || completion_due=$completion_until
        elif [[ "$completion_wait" = *[Uu][Nn][Tt][Ii][Ll]* || "$completion_wait" = *[Hh][Aa][Ss][Tt][Aa]* ]]; then
          completion_due=0
        fi
        sample_presence=dead
        if [ -n "${WORKER_COMPLETION_OWNER:-}" ] && [ "$(fm_backend_of_meta "$meta")" = herdr ]; then
          sample_presence='' sample_gen='' sample_time='' sample_target='' completion_target='' completion_remote=''
          { IFS=$'\t' read -r sample_time sample_gen sample_target sample_presence _ < "$STATE/worker-inventory/$task"; } 2>/dev/null || :
          fm_meta_get "$meta" window completion_target; fm_meta_get "$meta" remote_host completion_remote
          if [ "$sample_gen" != "${generation:-}" ] || [ -z "$sample_target" ] ||
            [ "$sample_target" != "$completion_target" ] || [ -n "$completion_remote" ] ||
            ! [[ "$sample_time" =~ ^[0-9]{1,12}$ ]] || [ "$sample_time" -lt "$((completion_now - 60))" ] ||
            [ "$sample_time" -gt "$((completion_now + 60))" ]; then sample_presence=''; fi
        fi
        if [ -n "$scan_sig" ] && [ "$completion_due" -gt "$completion_now" ] &&
          [ -n "${generation:-}" ] && [ "$receipt_gen" = "$generation" ] && [ "$sample_presence" = dead ] &&
          { [ "$kind" != ship ] || [ "${declared_verb:-}" != "done" ]; }; then
          watch_scan_completed+="$task"$'\t'"$scan_sig"$'\t'"$completion_now"$'\t'"$completion_due"$'\t0\t0\t0\n'
        fi
        continue
      fi
      parked=1
    fi
    marker="$STATE/.worker-idle-$task"
    kept=
    if [ "$parked" = 0 ]; then
      observation=$(fm_busy_classify_meta "$meta" "$task" "$STATE" '' observe)
      IFS=$'\t' read -r activity failure error_class error_message <<< "$observation"
      if [ -n "$failure" ]; then
        worker_report_turn_failure "$task" "$failure" "$error_class" "$error_message" ||
          triage_log "Codex failure notice could not be queued for $task" || :
      fi
      if [ "${activity%% *}" != idle ] && ! {
        [ "${activity%% *}" = unknown ] && [ "$landed" = 1 ] &&
          [ "$(fm_control_harness_family "$(fm_meta_get "$meta" harness)")" = codex ];
      }; then
        rm -f -- "$marker" "$STATE/.worker-wait-$task"
        if [ "${activity%% *}" = unknown ] && status_worker_wait_can_park "$STATE/$task.status" "$last" 1; then
          if [ "$finished" = 1 ]; then worker_kept_open_record "$task" "turn completion could not be verified: $activity"; fi
          fm_obligation_observe "park-$task" park-unverified "${generation:-}:$activity" \
            "worker $task has a result or wait, but turn completion is unverified ($activity)" "" "$task" || return 1
        else
          fm_obligation_clear "park-$task" || return 1
        fi
        if [ -z "$failure" ] && [ "$finished" = 0 ] && [ "$last_verb" != failed ] && codex_weekly_worker "$meta" &&
          ! fm_general_pause_applies "$STATE" "$task"; then
          codex_weekly_interrupt "$task" "$activity" || return 1
        fi
        continue
      fi
      status_declared_wait_line "$STATE/$task.status" wait_line
      if [ -z "$wait_line" ]; then
        status_worker_park_line "$STATE/$task.status" "$last" last
        status_is_own_job_wait "$last" && wait_line=$last
      fi
      own_open=
      [ -n "$wait_line" ] || [ "$landed" != 0 ] || own_open=$(status_own_open_decisions "$STATE/$task.status" "$kind")
      if [ -n "$wait_line" ]; then
        kept='a declared wait follows its result'
      elif [ -n "$own_open" ]; then
        kept="open decision ${own_open//$'\n'/ } "
      fi
      if [ -z "$kept" ] && [ "$finished" = 0 ] && [ "$last_verb" = resolved ]; then
        worker_wait_park "$task" "$last" "${generation:-}"
        if fm_task_parking_confirmed "$STATE/$task.parked"; then
          rm -f -- "$marker"
          continue
        fi
      fi
      if [ -n "$kept" ]; then
        rm -f -- "$marker"
        if [ "$finished" = 0 ]; then worker_wait_park "$task" "$last" "${generation:-}"; else worker_kept_open_record "$task" "$kept"; fi
        continue
      fi
    fi
    if [ "$finished" = 1 ]; then
      # The request lock remains held until the relay publishes its result.
      task_lifecycle_busy "$task" && continue
      [ ! -f "$STATE/$task.relay-ready" ] || continue
      for request in "$data/$task"/relay-request-*; do
        [ -f "$request" ] || continue
        if python3 "$SCRIPT_DIR/fm-worker-relay.py" --inflight "$data/$task"; then
          continue 2
        else
          [ "$?" -eq 1 ] || continue 2
        fi
        break
      done
      [ ! -f "$STATE/$task.relay-result" ] && [ ! -f "$STATE/$task.relay-result.reading" ] || continue
      # A live review board still needs its owner; the board list is read once
      # per tick, and an unreadable list keeps the worker open rather than guess.
      if [ -z "$boards_state" ]; then
        boards=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" bash "$SCRIPT_DIR/fm-lavish-watch.sh" owned 2>/dev/null) \
          && boards_state=ok || boards_state=error
      fi
      board=
      [ "$boards_state" = error ] || board=$(printf '%s\n' "$boards" | awk -F'\t' -v t="$task" '$1 == t { print $2; exit }')
      kept=
      [ "$boards_state" != error ] || kept='board ownership could not be read'
      [ -z "$board" ] || kept="it owns an open review board: $board"
      if [ -n "$kept" ]; then
        rm -f -- "$marker"
        worker_kept_open_record "$task" "$kept"
        continue
      fi
    fi
    if [ "$finished" = 0 ]; then
      fm_general_pause_applies "$STATE" "$task" && continue
      if [ "$last_verb" != failed ] &&
        fm_codex_weekly_is "$STATE" low && codex_weekly_worker "$meta"; then
        worker_wait_park "$task" "$last" "${generation:-}" codex-weekly-quota
        if fm_task_parking_confirmed "$STATE/$task.parked"; then
          rm -f -- "$marker"
          codex_weekly_park_notice "$STATE/$task.parked" || return 1
        fi
        continue
      fi
      if [ -s "$STATE/.idle-reviewed-$task" ]; then
        worker_wait_park "$task" "$last" "${generation:-}"
        if fm_task_parking_confirmed "$STATE/$task.parked"; then
          rm -f -- "$marker"
          continue
        fi
      fi
      worker_idle_record "$marker" "$meta" "$completion_now" || return 1
      if [ "$(age_of "$marker")" -ge 1800 ] && ! fm_general_pause_applies "$STATE" "$task" \
        && ! crew_is_provably_working "$task"; then
        reason="check: worker idle without a result or declared wait for over 30 minutes: $task; inspect or close with fm-teardown.sh --preserve"
        touch "$marker"
        watch_event_append check "worker-idle:$task" "$reason" || exit 1
        wake "$reason"
      fi
      continue
    fi
    pending=$(find "$STATE/$task.inbox" -maxdepth 1 -name '*.msg' -print -quit 2>/dev/null)
    if [ -n "$pending" ]; then
      worker_kept_open_record "$task" "unread steering ${pending##*/}"
      # A status addressed to a parked worker waits in its inbox for a resume,
      # which a finished worker never gets, while its close waits for that
      # message: on 8 Dec nine finished workers had stood so, the oldest since
      # 20 Nov, among them 1.7 with its favorable review unread. The stalemate
      # is the primary's to settle, under the same key as a refused close.
      if fm_task_parking_confirmed "$STATE/$task.parked"; then
        reason="check: worker automatic close held: $task finished and is parked, but its inbox message ${pending##*/} is unread; resume the worker to answer it, or once the message is routed close it with bin/fm-teardown.sh $task"
        fm_obligation_observe "close-$task" close-refused "$reason" "$reason" "$pending" "$task" || exit 1
      fi
      continue
    fi
    if [ "$kind" = ship ] && [ "$landed" = 0 ]; then
      # A published branch awaiting integration must remain available. Accept
      # only content in an integration target, never merely a pushed task
      # branch. Use teardown's same content check, including squash landings.
      fm_meta_get "$meta" project project; fm_meta_get "$meta" worktree wt
      fm_meta_get "$meta" base_branch base
      [ -n "$base" ] || base=$(fm_default_branch "$project")
      overlay=$(fm_local_integration_branch "$project")
      integrated=1
      for ref in "refs/heads/$base" "refs/remotes/origin/$base" "refs/heads/$overlay"; do
        if fm_local_content_in_ref "$wt" "$ref"; then integrated=0; break; fi
      done
      if [ "$integrated" != 0 ]; then
        [ "$parked" = 0 ] || continue
        worker_wait_park "$task" "$last" "${generation:-}"
        continue
      fi
    fi
    marker="$STATE/.worker-close-$task"
    age=$(age_of "$marker")
    [ "$age" -ge "$CHECK_INTERVAL" ] || continue
    if worker_close_refusal_stands "$task" "$marker" "$age"; then
      # A standing refusal is not retried, but its reminder keeps its own
      # deadline rather than waiting for the hourly retry.
      reason=''
      { IFS= read -r reason < "$STATE/.worker-close-refused-$task"; } 2>/dev/null || :
      [ -z "$reason" ] || fm_obligation_observe "close-$task" close-refused "$reason" "$reason" "" "$task" || exit 1
      # The park after the refusal ran under the watcher that refused, which
      # may have ended first; keep freeing the pane while the refusal stands.
      [ "$parked" = 1 ] || worker_wait_park "$task" "$last" "${generation:-}"
      continue
    fi
    # An interrupted pass must not leave a fresh refusal timestamp. Only
    # publish one after teardown actually refuses, preserving the start time.
    close_started=$marker
    if [ -n "${WORKER_COMPLETION_RUN_PID:-}" ]; then
      close_started="$STATE/.watch-worker-completion.progress"
      watcher_write_memo "$close_started" "$WORKER_COMPLETION_RUN_PID"
    else
      touch "$marker"
    fi
    rc=0
    teardown_args=("$task")
    [ "$landed" = 0 ] || teardown_args+=(--landed)
    if [ -n "${WORKER_COMPLETION_OWNER:-}" ]; then
      teardown_args+=(--watcher-close "$WORKER_COMPLETION_OWNER" "$WORKER_COMPLETION_OWNER_IDENTITY" "$generation")
    fi
    if [ -n "${WORKER_COMPLETION_RUN_PID:-}" ]; then
      output=$(exec env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
        python3 -B "$SCRIPT_DIR/fm-watch-close.py" "$WORKER_COMPLETION_RUN_PID" \
          "$WORKER_COMPLETION_OWNER" "$WORKER_CLOSE_TIMEOUT" "$(fm_timeout_grace)" "${teardown_args[@]}" 2>&1) || rc=$?
      if fm_timed_out "$rc" || [ "$rc" = 125 ] || [ "$rc" = 143 ]; then
        # A stopped close proves neither a refusal nor safe retirement.
        # Leave the records for ordinary locked revalidation on a later pass.
        WORKER_COMPLETION_INCOMPLETE=1
        if [ "$rc" != 124 ]; then
          watcher_write_memo "$STATE/.watch-worker-close.interrupted" "$task (supervisor exit $rc)"
        fi
        triage_log "automatic close interrupted: $task (exit $rc)"
        continue
      fi
    else
      output=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" bash "$SCRIPT_DIR/fm-teardown.sh" "${teardown_args[@]}" 2>&1) || rc=$?
    fi
    if [ "$rc" -eq 75 ] && [ -n "${WORKER_COMPLETION_OWNER:-}" ]; then
      rm -f -- "$marker"
      worker_completion_owner_current || worker_completion_revisit_first "$meta" "$task" || :
      continue
    fi
    if [ "$rc" = 0 ] || [ "$rc" = 4 ]; then
      rm -f -- "$marker" "$STATE/.worker-idle-$task" "$STATE/.worker-kept-$task" "$STATE/.worker-close-refused-$task"
      fm_obligation_clear "close-$task" || exit 1
      report=''
      if [ -f "$data/$task/report.md" ]; then
        report="; report=$data/$task/report.md"
      elif [ -f "$data/$task/report.html" ]; then
        report="; report=$data/$task/report.html"
      fi
      watch_info_record completion "worker automatically closed: $task; $last$report"
      continue
    else
      reason="check: worker automatic close refused: $task; $(printf '%s\n' "$output" | tail -3 | tr '\n' ' ')"
      # Keep the attempt time as the marker's time: an input that changed
      # while teardown ran must still count as newer than the refusal.
      if ! { printf 'refused\n' > "$marker.$$" && touch -r "$close_started" "$marker.$$" && mv -f -- "$marker.$$" "$marker"; }; then
        rm -f -- "$marker.$$"
      fi
    fi
    fm_obligation_observe "close-$task" close-refused "$reason" "$reason" "" "$task" || exit 1
    # The refusal waits on its owner, not on the worker, so free the idle pane
    # meanwhile: parking keeps the worktree and records, a steer still resumes
    # the worker, and the close is retried until the refusal clears.
    [ "$parked" = 1 ] || worker_wait_park "$task" "$last" "${generation:-}"
    if ! fm_general_pause_applies "$STATE" "$task" && \
      [ "$(cat "$STATE/.worker-close-refused-$task" 2>/dev/null || true)" != "$reason" ]; then
      watch_event_append check "worker-close:$task" "$reason" || exit 1
      printf '%s\n' "$reason" > "$STATE/.worker-close-refused-$task" || exit 1
      wake "$reason"
    fi
  done
  watcher_scan_record completion
}

worker_completion_cleanup() {
  local rc=$? elapsed=$((SECONDS - WORKER_COMPLETION_STARTED)) ended
  [ "${WORKER_COMPLETION_INCOMPLETE:-0}" = 0 ] || rc=124
  fm_diag_emit operation.stage operation=worker-completion stage=pass run="$WORKER_COMPLETION_RUN_PID" \
    ms="$((elapsed * 1000))" rc="$rc"
  if [ "$rc" = 0 ] && worker_completion_owner_current; then
    ended=${EPOCHSECONDS:-$(fm_platform_epoch)} && printf '%s %s\n' "$ended" "$elapsed" > "$STATE/.watch-worker-completion.done" 2>/dev/null || :
    [ ! -f "$STATE/.watch-worker-completion.stalled" ] || rm -f -- "$STATE/.watch-worker-completion.stalled"
  fi
  fm_lock_release "$WORKER_COMPLETION_LOCK"
}

worker_completion_run() {
  WORKER_COMPLETION_OWNER=$WATCHER_PID WORKER_COMPLETION_OWNER_IDENTITY=$FM_WATCH_DELIVERY_IDENTITY
  unset WATCHER_PID
  worker_completion_owner_current || return 0
  fm_current_pid WORKER_COMPLETION_RUN_PID || return 1
  WORKER_COMPLETION_LOCK="$STATE/.watch-worker-completion.lock"
  fm_lock_try_acquire "$WORKER_COMPLETION_LOCK" || return 0
  # The pass lock serializes quota sampling. A long archive needs the
  # separate close guard, but must not keep the balance stale until release.
  trap 'fm_lock_release "$WORKER_COMPLETION_LOCK"' EXIT
  trap 'exit 143' TERM
  worker_completion_owner_current || return 0
  WORKER_COMPLETION_STARTED=$SECONDS
  # Only the polling owner delivers or acknowledges rows and advances its beacon.
  wake() { return 0; }
  # shellcheck source=bin/fm-control-lib.sh
  . "$SCRIPT_DIR/fm-control-lib.sh"
  # Preserve an open interval before refreshing a stale reading or reducing
  # credits below the reserve in this same pass.
  fm_quota_floor_rearm "$STATE" || triage_log "Codex weekly floor notice could not be rearmed"
  codex_weekly_refresh || triage_log "Codex weekly quota observation unavailable"
  codex_weekly_quiet_notice || triage_log "Codex weekly floor notice could not be queued"
  # A killed pass can leave its close supervisor finishing the TERM grace.
  # Its kernel lock covers that gap even after the ordinary PID lock expires.
  if [ -s "$STATE/.watch-worker-close.guard" ] &&
    ! FM_STATE_OVERRIDE="$STATE" python3 -B "$SCRIPT_DIR/fm-watch-close.py" --available; then
    # Let this watcher take a turn before background maintenance starts
    # another preserving close. No receipt here certifies a finished visit.
    if worker_completion_owner_current; then
      watcher_write_memo "$STATE/.watch-worker-completion.waiting" "$WORKER_COMPLETION_OWNER"
    fi
    return 0
  fi
  if [ -f "$STATE/.watch-worker-completion.waiting" ]; then
    rm -f -- "$STATE/.watch-worker-completion.waiting" || return 1
  fi
  WORKER_COMPLETION_PROGRESS_AT=$((SECONDS + 15))
  WORKER_COMPLETION_INCOMPLETE=0
  trap worker_completion_cleanup EXIT
  worker_completion_owner_current || return 0
  worker_completion_tick
}

# Back to back, the pass kept one process chain busy all the time. A worker
# record changed since the last pass ends at once; with no such change the pass
# rests at least FM_WORKER_COMPLETION_REST_SECS (30). Cap the contribution
# from elapsed time, including old receipts left by interrupted passes.
worker_completion_rested() {
  local mark="$STATE/.watch-worker-completion.done" ended='' took='' rest=${FM_WORKER_COMPLETION_REST_SECS:-30} now record task signature checked due remaining
  { read -r ended took < "$mark"; } 2>/dev/null || return 0
  case "$ended:$took:$rest" in *[!0-9:]*|:*|*::*|*:) return 0 ;; esac
  for record in "$STATE"/*.meta "$STATE"/*.status "$STATE"/*.turn-ended "$STATE"/*.parked \
    "$STATE"/*.inbox "$STATE"/*.inbox/*.msg "$STATE"/*.jobs "$STATE"/*.jobs/*.json; do
    [ "$record" -nt "$mark" ] && return 0
  done
  [ "$took" -le 60 ] || took=60
  [ "$took" -gt "$rest" ] && rest=$took
  now=${EPOCHSECONDS:-$(fm_platform_epoch)} || return 0
  if [ -f "$STATE/.watch-scan-completion" ] && [ ! -L "$STATE/.watch-scan-completion" ]; then
    while IFS=$'\t' read -r task signature checked due remaining; do
      [[ "$due" =~ ^[0-9]{1,12}$ ]] || continue
      [ "$due" -eq 0 ] || [ "$now" -lt "$due" ] || return 0
    done < "$STATE/.watch-scan-completion"
  fi
  [ $((now - ended)) -ge "$rest" ] || [ "$now" -lt "$ended" ]
}

WORKER_COMPLETION_PID=
WORKER_COMPLETION_BIRTH=
worker_completion_health() {
  local file="$STATE/.watch-worker-close.interrupted" detail owner progress holder prior reason
  local marker="$STATE/.watch-worker-completion.stalled" guard="$STATE/.watch-worker-close.guard"
  if [ ! -e "$file.reading" ] && [ -f "$file" ] && [ ! -L "$file" ]; then
    mv -f -- "$file" "$file.reading" 2>/dev/null || :
  fi
  file="$file.reading"
  if [ -f "$file" ] && [ ! -L "$file" ] && IFS= read -r detail < "$file"; then
    reason="check: worker completion interrupted an automatic close: $detail. Recheck its task and pending work."
    if watch_event_append_try check worker-completion:close "$reason"; then
      triage_log "$reason"
      rm -f -- "$file"
    fi
  fi
  holder="$STATE/.watch-worker-completion.lock/pid"
  [ -s "$holder" ] || holder=$guard
  [ -f "$holder" ] && [ ! -L "$holder" ] && [ -s "$holder" ] || return 0
  [ "$SECONDS" -ge "${WORKER_COMPLETION_HEALTH_AT:-0}" ] || return 0
  WORKER_COMPLETION_HEALTH_AT=$((SECONDS + 15))
  fm_lock_read_value owner "$holder"
  progress="$STATE/.watch-worker-completion.progress"
  [ ! -L "$progress" ] && [ "$progress" -nt "$holder" ] || progress=$holder
  [ "$(age_of "$progress")" -ge 300 ] || return 0
  if [ "$holder" = "$guard" ]; then
    # The kernel can confirm an inherited lock even after its creator died.
    FM_STATE_OVERRIDE="$STATE" python3 -B "$SCRIPT_DIR/fm-watch-close.py" --available && return 0
    detail="automatic close guard still held or unverifiable"
  else
    fm_lock_owner_gone "$STATE/.watch-worker-completion.lock" "$owner" && return 0
    detail="owner $owner"
  fi
  fm_lock_read_value prior "$marker"
  [ "$prior" != "$owner" ] || return 0
  fm_lock_read_value prior "$holder"
  [ "$prior" = "$owner" ] || return 0
  reason="check: worker completion stalled for at least five minutes ($detail). Inventory refresh does not verify automatic close or park. Inspect ownership before recovery."
  if watch_event_append_try check worker-completion:stalled "$reason"; then
    triage_log "$reason"
    watcher_write_memo "$marker" "$owner"
  fi
}

worker_completion_start() {
  # Run before both the active-pass and the adaptive rest checks.
  if [ "$(age_of "$STATE/.watch-worker-inventory.done")" -ge 60 ]; then
    watcher_stage_start inventory worker_inventory_tick
  fi
  worker_completion_health
  if [ -n "$WORKER_COMPLETION_PID" ]; then
    # A reused PID in the watcher's fast path must not prevent the lock
    # owner from checking its receipt. Never wait for the new occupant.
    if fm_lock_process_birth "$WORKER_COMPLETION_PID"; then
      if [ -z "$WORKER_COMPLETION_BIRTH" ] || [ "$WORKER_COMPLETION_BIRTH" = "$FM_LOCK_PROCESS_BIRTH" ]; then
        return 0
      fi
    else
      fm_pid_alive "$WORKER_COMPLETION_PID" && return 0
      wait "$WORKER_COMPLETION_PID" 2>/dev/null || true
    fi
    WORKER_COMPLETION_PID=''
    WORKER_COMPLETION_BIRTH=''
  fi
  pause_operation_running "$STATE/.watch-worker-completion.lock" && return 0
  worker_completion_rested || return 0
  # A successor can encounter an older pass finishing a lifecycle operation.
  # The child owns its lock until that operation returns and stops at the next task.
  (
    trap - EXIT HUP INT TERM
    worker_completion_run
  ) </dev/null >/dev/null 2>&1 &
  WORKER_COMPLETION_PID=$!
  if fm_lock_process_birth "$WORKER_COMPLETION_PID"; then
    WORKER_COMPLETION_BIRTH=$FM_LOCK_PROCESS_BIRTH
  fi
}

# A resume removes its park receipt only after the replacement is confirmed,
# so a resume stopped in between leaves the earlier launch's receipt beside a
# live worker. Every later pass then skipped that worker, which could never be
# parked again. A receipt naming another spawn generation than the task record
# is retired into the task's data folder, unless a lifecycle step is running.
worker_park_receipt_retire_superseded() {  # <task> <current spawn generation>
  local task=$1 current=$2 receipt="$STATE/$1.parked" recorded name data=${FM_DATA_OVERRIDE:-$FM_HOME/data}
  [ -n "$current" ] || return 1
  recorded=$(fm_meta_get "$receipt" spawn_gen)
  [ -n "$recorded" ] && [ "$recorded" != "$current" ] || return 1
  ! task_lifecycle_busy "$task" || return 1
  mkdir -p "$data/$task" || return 1
  name="parked-superseded.${EPOCHSECONDS:-$(fm_platform_epoch)}"
  mv -f -- "$receipt" "$data/$task/$name" || return 1
  triage_log "retired the park receipt of $task's earlier launch $recorded (now $current); kept as data/$task/$name"
}

# Record once, per distinct reason, why a done worker stays open.
worker_kept_open_record() {  # <task> <reason>
  local marker="$STATE/.worker-kept-$1"
  [ "$(cat "$marker" 2>/dev/null)" != "$2" ] || return 0
  printf '%s\n' "$2" > "$marker" || return 0
  watch_info_record kept "worker done but kept open: $1; $2"
}

# Surfaced-marker bookkeeping for the heartbeat backstop is owned by
# fm-push-transition-lib.sh because push and poll paths must write one format.
# Mark each actionable status log through the endpoint captured by the heartbeat
# scan. Called after the backstop enqueues its wake, so the same events are not
# re-surfaced by the next heartbeat.
mark_all_captain_relevant_surfaced() {
  local f endpoint ident rc=0
  while IFS=$'\t' read -r f endpoint ident; do
    [ -n "$f" ] || continue
    if [ "$endpoint" = ERROR ]; then
      mark_surface_reported "$f" "$ident" || rc=1
    else
      mark_surfaced "$f" "$endpoint" "$ident" || rc=1
    fi
  done <<EOF
$FM_HEARTBEAT_SURFACE_ENDPOINTS
EOF
  return "$rc"
}

# Cheap heartbeat fleet-scan (the always-on twin of the daemon's catch-all). 0 if
# any status log carries a captain-relevant event past the position already
# surfaced to firstmate (.hb-surfaced-<task>). It walks every log rather than only
# those whose LAST line looks captain-relevant, because the event this backstop
# most needs to catch is precisely one a later routine append has already moved
# past. Detection only updates a reusable scan memo. The caller enqueues
# first, then marks surfaced. Because every captain-relevant signal/stale already marks itself
# surfaced when it wakes firstmate, this normally finds nothing and the heartbeat
# is absorbed; it surfaces only an event the per-wake path absorbed by mistake -
# the fail-safe backstop.
heartbeat_scan_finds_actionable() {
  local f task record rest endpoint ident rc found=1 sig marker exclude
  local watch_scan_rows watch_scan_completed='' scan_sig scan_prior now
  local _FM_OBSERVED_BATCH_N=0 _FM_OBSERVED_PATH _FM_OBSERVED_SIZE _FM_OBSERVED_IDENT
  local -a _FM_OBSERVED_BATCH_NAMES _FM_OBSERVED_BATCH_ROWS candidates
  candidates=()
  # Same self-home exclusion as scan_signals: a remote mate's parent channel
  # must not come back through the heartbeat fail-safe backstop.
  exclude=$(status_scan_parent_channel_exclude "$STATE")
  FM_HEARTBEAT_SURFACE_ENDPOINTS=''
  fm_epoch_seconds_to now
  watcher_scan_inputs heartbeat "$now"
  for f in "$STATE"/*.status; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    [ "$f" = "$exclude" ] && continue
    task=${f##*/}; task=${task%.status}
    watcher_scan_lookup "$task"
    [ "$scan_sig" != closed ] || continue
    if [ -n "$scan_prior" ]; then
      watch_scan_completed+="$task"$'\t'"$scan_prior"$'\n'
    else
      candidates+=("$f")
    fi
  done
  _status_observe_batch ${candidates[@]+"${candidates[@]}"}
  for f in ${candidates[@]+"${candidates[@]}"}; do
    task=${f##*/}; task=${task%.status}
    watcher_scan_lookup "$task"
    status_heartbeat_seen_marker_path_to marker "$STATE" "$task"
    # An upgraded home can already have the exact position and signature
    # that a no-change scan would write again. Certify that unchanged input
    # without opening the status log or rewriting its marker.
    if [ -n "$scan_sig" ] && [ -f "$f" ] && [ -r "$f" ] && [ ! -L "$f" ] &&
      [ -w "$marker" ] && [ ! -L "$marker" ] && status_presentation_marker_load "$marker" &&
      _status_ident_and_size "$f" &&
      [ "$STATUS_PRESENTATION_CLASSIFIED" = "${_FM_OBSERVED_SIZE}@${_FM_OBSERVED_IDENT}" ] &&
      status_observed_signature "$f" "$_FM_OBSERVED_SIZE" "$_FM_OBSERVED_IDENT" sig "$_FM_OBSERVED_PATH" &&
      [ "$STATUS_PRESENTATION_REPORTED" = "$sig" ]; then
      watch_scan_completed+="$task"$'\t'"$scan_sig"$'\t'"$now"$'\t0\t0\t0\t0\n'
      continue
    fi
    record=''; rc=0
    status_span_first_actionable_record "$f" "$(hb_surfaced_offset "$task")" record || rc=$?
    [ "$rc" -eq 1 ] && [ -z "$record" ] && continue
    if [ "$rc" -eq 2 ]; then
      sig=$(status_observed_signature "$f")
      status_presentation_marker_reported_matches "$marker" "$sig" && continue
      FM_HEARTBEAT_SURFACE_ENDPOINTS="${FM_HEARTBEAT_SURFACE_ENDPOINTS}${f}"$'\t'"ERROR"$'\t'"${sig}"$'\n'
      found=0
      continue
    fi
    endpoint=${record%%$'\t'*}; rest=${record#*$'\t'}; ident=${rest%%$'\t'*}
    FM_HEARTBEAT_SURFACE_ENDPOINTS="${FM_HEARTBEAT_SURFACE_ENDPOINTS}${f}"$'\t'"${endpoint}"$'\t'"${ident}"$'\n'
    [ "$rc" -eq 0 ] && found=0
  done
  watcher_scan_record heartbeat
  return "$found"
}

# event_wait_or_sleep: the terminal wait of each supervision cycle. For a home
# with push-capable windows (herdr), it replaces the blind `sleep POLL` with a
# bounded wait on the backend's native transition stream, so a crew going
# `blocked` wakes the supervisor sub-second instead of after the stale-pane
# wedge timer. For every other home - no push-capable window, backend not
# capable, or the event path proven unreliable this process - it sleeps POLL,
# byte-for-byte today's behavior. The poll loop above still runs every cycle, so
# this only ever SHORTENS latency; it can never drop an escalation (the poll
# loop is the permanent fail-closed backstop). This preserves the single live
# supervision cycle: the reader is a short-lived subprocess of THIS watcher, not
# a second watcher, so every guard/beacon/arm/turn-end mechanism is unchanged.
event_wait_or_sleep() {
  local w b session first_backend="" first_session="" rec rc
  local poll_wait=${1:-$POLL}
  local windows=()
  while IFS= read -r w; do
    b=$(window_backend "$w")
    fm_backend_has_push "$b" || continue
    # Secondmate endpoints are supervised via status writes, not pane/agent
    # state (an idle or blocked secondmate agent pane is healthy by design), so
    # they are excluded from the fast escalation exactly as the stale loop skips
    # them.
    [ "$(window_kind "$w")" = secondmate ] && continue
    session=${w%%:*}
    if [ -z "$first_backend" ]; then first_backend=$b; first_session=$session; fi
    # One socket connection covers one backend+session; a home normally has a
    # single herdr session. A window in a different backend/session stays on the
    # poll path this cycle.
    if [ "$b" != "$first_backend" ] || [ "$session" != "$first_session" ]; then
      continue
    fi
    windows+=("$w")
  done < <(recorded_windows)

  if [ "${#windows[@]}" -eq 0 ]; then
    sleep "$poll_wait"
    return
  fi

  # Memoized capability probe (fm_backend_events_capable runs a heavy schema
  # read); re-probed only when the backend/session key changes.
  if [ "$_event_cap_key" != "$first_backend:$first_session" ]; then
    _event_cap_key="$first_backend:$first_session"
    if fm_backend_events_capable "$first_backend" "$first_session"; then
      _event_cap_ok=1
    else
      _event_cap_ok=0
    fi
    _event_cap_fails=0
  fi
  if [ "$_event_cap_ok" != 1 ]; then
    sleep "$poll_wait"
    return
  fi

  rec=$(FM_BACKEND_EVENTS_CAPABILITY_CONFIRMED=1 fm_backend_wait_transition "$first_backend" "$first_session" "$poll_wait" "$STATE" "${windows[@]}")
  rc=$?
  case "$rc" in
    0)
      _event_cap_fails=0
      handle_push_transition "$first_backend" "$first_session" "$rec"
      ;;
    2)
      # Event path unusable this cycle (connect/subscribe failure). Sleep the
      # budget and count toward the runtime-disable threshold; past it, drop to
      # pure polling for the rest of this watcher process.
      _event_cap_fails=$((_event_cap_fails + 1))
      [ "$_event_cap_fails" -ge "$EVENT_CAP_FAIL_MAX" ] && _event_cap_ok=0
      sleep "$POLL"
      ;;
    *)
      # 1: a clean full-budget wait with no actionable edge - the reader already
      # blocked ~POLL, so just continue; the next cycle re-scans.
      _event_cap_fails=0
      ;;
  esac
}

# Admission reminders are owned by bin/fm-spawn.sh's capacity contract.
refresh_spawn_deferral_cause() {  # <cause> <marker>...
  local held cause=$1
  shift
  [ -n "$cause" ] || return 0
  # The capacity owner decides admission. Its CPU reason is a known gap class.
  if [[ "$cause" = 'cpu: '* || "$cause" = *'; cpu: '* ]]; then
    cause="[cpu-admission] $cause"
  fi
  for held in "$@"; do
    [ -f "$held" ] || continue
    [ "$(cat "$held.reason" 2>/dev/null)" = "$cause" ] || printf '%s\n' "$cause" > "$held.reason" || return 1
  done
}

# A home-wide deferral holds the work order. A project or account-specific
# constraint can leave capacity for other work.
spawn_deferral_holds_line() {  # <task-id>
  if fm_dispatch_wait_read "$1"; then
    case "$FM_DISPATCH_WAIT_TRIGGER" in
      codex-weekly-quota|treehouse-slot-available) return 1 ;;
    esac
  fi
  case "$(cat "$STATE/$1.spawn-deferred.reason" 2>/dev/null)" in
    project\ *) return 1 ;;
    *) return 0 ;;
  esac
}

spawn_retry_active() {
  local pid replay_pid replay_task
  IFS= read -r pid 2>/dev/null < "$STATE/.spawn-retry.pid" && fm_pid_alive "$pid" || return 1
  if [ "${1:-}" = identify ]; then
    # Fresh batches and older watchers only publish a PID.
    SPAWN_RETRY_TASK=
    if { IFS=' ' read -r replay_pid replay_task; } 2>/dev/null < "$STATE/.spawn-retry-task" &&
       [ "$pid" = "$replay_pid" ]; then
      SPAWN_RETRY_TASK=$replay_task
    fi
  fi
}

# A spawn publishes provisional metadata before its backlog commit. Use the
# lock it holds through commit or rollback before retiring a saved dispatch.
retire_dispatched_request() (  # <task-id>
  local id=$1 meta="$STATE/$1.meta" lock
  lock=$(fm_meta_lock_path "$meta") || return 1
  fm_lock_try_acquire "$lock" || return 0
  trap 'fm_lock_release "$lock"' EXIT
  [ -f "$meta" ] || return 0
  fm_dispatch_wait_clear "$id" || return 1
  rm -f -- "$STATE/$id.spawn-deferred" "$STATE/$id.spawn-deferred.reason"
)

# Classify the saved installation invocation before trying project admission.
# The launcher still verifies its exact bytes and owns admission and trust.
deferred_installation_scout() (  # <task-id> <scratch> <brief> <saved argv>...
  local id=$1 scratch=$2 brief=$3 data=${FM_DATA_OVERRIDE:-$FM_HOME/data}
  shift 3
  fm_task_id_creation_valid "$id" || return 1
  [[ "$data" = /* ]] && [ ! -L "$data" ] && [ "$scratch" = "$data/$id/work" ] &&
    [ "$brief" = "$data/$id/brief.md" ] && [ ! -e "$scratch" ] && [ ! -L "$scratch" ] || return 1
  fm_spawn_parse_arguments "$@" >/dev/null 2>&1 || return 1
  [ "$INSTALLATION" -eq 1 ] && [ "${POS[0]:-}" = "$id" ] &&
    fm_installation_scout_brief_valid "$data/$id" >/dev/null 2>&1
)

# A saved launch that can never be replayed used to return quietly, keep its
# marker and so hold the line: every briefed task behind it waited forever
# (an invalid installation scout blocked the queue from late November). Drop
# it and tell the primary once; autodispatch launches the task from its brief.
drop_unreplayable_deferral() {  # <task-id> <why>
  rm -f -- "$STATE/$1.spawn-deferred" "$STATE/$1.spawn-deferred.reason" || return 1
  fm_wake_append check "spawn-deferred-$1" \
    "check: the saved launch of $1 cannot be replayed ($2); it was dropped, and the task launches from its brief when ready"
}

# Only the current negative verdict can avoid replay. A changed reason,
# recovery, a missing receipt or a failed probe requires the full launcher.
spawn_desktop_still_full() { # <task>
  local prior='' verdict rc=0
  [ -f "$CONFIG/desktop-reserve" ] && [ ! -L "$CONFIG/desktop-reserve" ] || return 1
  fm_lock_read_value prior "$STATE/$1.spawn-deferred.reason"
  [ "$prior" = 'machine: desktop CPU budget in use' ] || return 1
  verdict=$(FM_HOME="$FM_HOME" FM_CONFIG_OVERRIDE="$CONFIG" FM_STATE_OVERRIDE="$STATE" \
    python3 -B "$SCRIPT_DIR/fm-governor.py" admit session --owner "$1" --no-reserve 2>/dev/null) || rc=$?
  [ "$rc" = 75 ] && [ "$verdict" = 'defer desktop CPU budget in use' ]
}

# The replayed launch runs beside the watcher, never inside its poll cycle:
# under load fm-spawn.sh can take minutes, and the liveness beacon is touched
# once per cycle. One replay at a time keeps launches serial, as before. The
# replay leaves its outcome for the watcher to log and to report on a later
# cycle, so the watcher stays the one that wakes.
retry_deferred_spawn() {  # <task-id> <task-brief> [order-revision]
  local marker="$STATE/$1.spawn-deferred" id=$1 project capacity_config project_lock reason arg out
  local installation=0
  local -a args
  spawn_retry_active && return 0
  # An attempt can finish between collection and selection in the same poll.
  [ ! -e "$STATE/.spawn-retry-result-$id" ] || return 0
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 0
  args=()
  {
    IFS= read -r project || [ -n "$project" ] || return 0
    while IFS= read -r -d '' arg; do
      args+=("$arg")
      [ "$arg" != --installation ] || installation=1
    done
  } < "$marker"
  if [ "$installation" -eq 1 ]; then
    if [ -n "$arg" ] || ! deferred_installation_scout "$id" "$project" "$2" "${args[@]}"; then
      drop_unreplayable_deferral "$id" 'its installation scout invocation or brief is no longer valid'
      return
    fi
  elif [ ! -d "$project" ]; then
    drop_unreplayable_deferral "$id" "its project $project is missing"
    return
  fi
  # A marker without an invocation only produces an advisory notice, so keep
  # its load headroom. A saved launch uses the brief's admission verdict
  # without that extra margin. The spawner checks again under reservation.
  if [ "${#args[@]}" -eq 0 ]; then
    if ! out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
      bash "$SCRIPT_DIR/fm-capacity.sh" --admit-notice --task-brief "$2" 2>&1 >/dev/null); then
      reason=$(printf '%s\n' "$out" | sed -n 's/^deferred: .* does not admit another lane: //p; s/^fm-capacity: \(defaults\/\)\{0,1\}config\/lane-capacity[^:]*: /invalid lane capacity: /p' | head -n 1)
      refresh_spawn_deferral_cause "$reason" "$marker" || return 1
      return 0
    fi
  fi
  # A dispatch saved before admission needs a native verdict. If the project
  # is full, spawn records that cause and unrelated projects can proceed.
  if [ "$installation" -eq 0 ] && [ "$(cat "$marker.reason" 2>/dev/null)" != "$FM_DISPATCH_TASK_SET_WAIT" ]; then
    capacity_config=$(fm_project_capacity_config_dir "$FM_HOME" "$CONFIG") || return 0
    fm_project_capacity_lookup "$capacity_config" "$(basename "$project")" || return 0
    if [ -n "$FM_PROJECT_CAPACITY" ]; then
      project_lock=$(fm_treehouse_project_lock_path "$project") || return 0
      fm_project_capacity_occupants "$project_lock" "$project" "$STATE" "$id" || return 0
      [ "$FM_PROJECT_CAPACITY_OCCUPANTS" -lt "$FM_PROJECT_CAPACITY" ] || return 0
    fi
  fi
  if [ "${#args[@]}" -eq 0 ]; then
    rm -f -- "$marker" "$marker.reason" || return 1
    reason="check: capacity available: retry deferred task $id"
    fm_wake_append check "spawn-deferred-$id" "$reason" || return 1
    [ ! -e "$CONFIG/fleet-ledger" ] || printf '%s\n' '{}' | FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG \
      "$SCRIPT_DIR/fm-fleet-ledger.sh" entity task.dispatch_wait "$id" >/dev/null 2>&1 || true
    printf '%s\n' "$reason"
    return 0
  fi
  (
    local prior_wait rc detail outcome
    spawn_desktop_still_full "$id" && exit 0
    prior_wait=$(cat "$STATE/$id.dispatch-wait" 2>/dev/null || :)
    rc=0
    out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
      FM_SPAWN_NO_GUARD=1 FM_AUTODISPATCH=1 FM_SPAWN_DEFERRED_RETRY=1 FM_WORK_DISPATCH_ORDER="${3:-}" \
      "$SCRIPT_DIR/fm-spawn.sh" "${args[@]}" 2>&1 </dev/null) || rc=$?
    # Keep the first error ahead of later rollback errors. For a refusal
    # without an error prefix, keep the deferral or the native work refusal
    # ahead of later cleanup output.
    detail=$(printf '%s\n' "$out" | awk -v rc="$rc" '
      /^error:/ { error = $0; exit }
      (/^deferred:/ || /^\{.*"state"[[:space:]]*:[[:space:]]*"rejected"/) && !refusal { refusal = $0 }
      NF { last = $0 }
      END {
        if (error) print error
        else if (rc != 0) print (refusal ? refusal : last)
      }')
    detail=${detail//$'\t'/ }
    detail=${detail//$'\r'/ }
    [ "$rc" -eq 0 ] || detail=${detail:-no diagnostic output}
    outcome="exit $rc${detail:+; ${detail:0:300}}"
    reason=
    case "$rc" in
      0)
        if rm -f -- "$marker" "$marker.reason"; then
          reason=$(printf '%s\n' "$out" | sed -n 's/^note: re-resolved the saved dispatch of [^:]*: //p' | head -n 1)
          reason="check: capacity available: launched deferred task $id with ${reason:+a re-resolved dispatch: }${reason:-its original dispatch}"
        else
          outcome="$outcome (could not retire saved launch)"
        fi ;;
      "$FM_PROJECT_CAPACITY_DEFER_EXIT"|78) ;;  # Preserve native admission and order reselection.
      76)
        # Retry the exact saved request once the allocation lock clears.
        rm -f -- "$STATE/.autodispatch-lock-$id" ;;
      *)
        if [ "$(cat "$STATE/$id.dispatch-wait" 2>/dev/null || :)" = "$prior_wait" ]; then
          fm_dispatch_wait_record "$id" internal "spawn-$rc" "The saved launch failed with $outcome." ||
            outcome="$outcome (could not record dispatch wait)"
        fi ;;
    esac
    printf '%s\n%s\n' "$outcome" "$reason" > "$STATE/.spawn-retry-tmp-$id" &&
      mv -f -- "$STATE/.spawn-retry-tmp-$id" "$STATE/.spawn-retry-result-$id"
  ) </dev/null >/dev/null 2>&1 &
  local pid=$!
  printf '%s %s\n' "$pid" "$id" > "$STATE/.spawn-retry-task" &&
    printf '%s\n' "$pid" > "$STATE/.spawn-retry.pid"
}

# Launch the ready tasks outside the poll, in queue order. A launch takes
# minutes on a loaded host, and a poll that waited for it left every other
# signal unserved. The launches share the saved replay's single-launch slot,
# and the next poll reports them.
ready_launch_start() {  # <order-revision> <task-id>...
  local order_revision=$1
  shift
  rm -f -- "$STATE/.spawn-retry-task" || return 1
  (
    local id candidate rc result out stop episode balance
    for candidate in "$@"; do
      if [[ "$candidate" = unblocked:* ]]; then
        id=${candidate#unblocked:}
        fm_autodispatch_paused "$STATE" && break
        if backlog_blocked_resume_due "$id"; then
          FM_WORK_DISPATCH_ORDER="$order_revision" pause_resume_worker "$id" backlog-blocked || :
        fi
        continue
      fi
      if [[ "$candidate" = resume:* ]]; then
        id=${candidate#resume:}
        fm_autodispatch_paused "$STATE" && break
        if ! fm_codex_weekly_is "$STATE" available || ! codex_weekly_resume_due "$id"; then break; fi
        episode=$FM_CODEX_WEEKLY_EPISODE balance=$FM_CODEX_WEEKLY_BALANCE
        if FM_WORK_DISPATCH_ORDER="$order_revision" pause_resume_worker "$id" codex-weekly-quota; then
          codex_weekly_notice resume "$episode" "$balance" "${quota_resume_tasks:-$id}" || exit 1
        fi
        break
      fi
      id=$candidate
      ready_dispatch_in_progress "$id" && continue
      rc=0 result=other
      out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" FM_WORK_DISPATCH_ORDER="$order_revision" \
        bash "$SCRIPT_DIR/fm-autodispatch.sh" "$id" 2>&1 </dev/null) || rc=$?
      stop=0
      case "$rc" in
        0) fm_dispatch_wait_clear "$id" || exit 1
           result=launched ;;
        75)
          # Only a shared limit can defer all the remaining candidates.
          watcher_capacity_query --admit || stop=1
          # A lighter task behind it must not take the capacity this one waits for.
          ! spawn_deferral_holds_line "$id" || stop=1 ;;
        76) # A supervised waiter can retry without waiting for a poll.
          if ! python3 "$SCRIPT_DIR/fm-task-job.py" --autodispatch "$STATE" "$id" "$FM_HOME" "$CONFIG" "$order_revision" ||
            ! python3 "$SCRIPT_DIR/fm-task-job.py" --dispatch "$STATE"; then
            printf '%s\n' 'error: could not start automatic allocation waiter' > "$STATE/.autodispatch-failed-$id"
            result=failed
          fi ;;
        77|78) stop=1 ;;  # Pause or superseded selection: recompute the batch.
        3)
          # The dispatcher recorded its own input, dependency or permission
          # result before returning the ordinary "not auto-launchable" code.
          if ! ready_dispatch_in_progress "$id" && fm_dispatch_wait_read "$id"; then
            fm_dispatch_wait_publish "$id" >/dev/null || triage_log "dispatch wait notice unavailable for $id"
          fi ;;
        *)
          if ! ready_dispatch_in_progress "$id"; then
            fm_dispatch_wait_auto_failure "$id" "$rc" "$out" || exit 1
            fm_dispatch_wait_publish "$id" >/dev/null || triage_log "dispatch wait notice unavailable for $id"
          fi
          ;;
      esac
      printf '%s\n' "$result" > "$STATE/.ready-launch-tmp-$id" && mv -f -- "$STATE/.ready-launch-tmp-$id" "$STATE/.ready-launch-result-$id"
      [ "$stop" -eq 0 ] || break
    done
  ) </dev/null >/dev/null 2>&1 &
  printf '%s\n' "$!" > "$STATE/.spawn-retry.pid"
}

# A worker parked on open backlog blockers returns once its row is listed as
# a ready continuation again; the caller passes only such rows.
backlog_blocked_resume_due() {  # <task>
  local id=$1 receipt="$STATE/$1.parked" cause phase
  [ -f "$receipt" ] && [ ! -L "$receipt" ] || return 1
  fm_meta_get "$receipt" park_cause cause
  [ "$cause" = backlog-blocked ] || return 1
  fm_meta_get "$receipt" park_phase phase
  [ "$phase" = parked ] || return 1
  fm_dispatch_wait_may_retry "$id" || return 1
  ! fm_general_pause_applies "$STATE" "$id" && ! task_lifecycle_busy "$id" &&
    ! watch_task_finished "$id" &&
    { [ ! -e "$STATE/.pause-resume-failed-$id" ] || [ "$(age_of "$STATE/.pause-resume-failed-$id")" -ge 120 ]; }
}

codex_weekly_resume_due() {  # <task>; the caller owns freshness and backlog order
  local id=$1 receipt="$STATE/$1.parked" cause phase
  [ -f "$receipt" ] && [ ! -L "$receipt" ] || return 1
  fm_meta_get "$receipt" park_cause cause
  [ "$cause" = codex-weekly-quota ] || return 1
  fm_meta_get "$receipt" park_phase phase
  [ "$phase" = parked ] ||
    { [ "$phase" = stopping ] && compgen -G "$STATE/$id.inbox/*.msg" >/dev/null; } || return 1
  if fm_dispatch_wait_read "$id" && [ "$FM_DISPATCH_WAIT_TRIGGER" = treehouse-slot-available ]; then
    fm_dispatch_wait_may_retry "$id" || return 1
  fi
  ! fm_general_pause_applies "$STATE" "$id" && ! task_lifecycle_busy "$id" &&
    ! watch_task_finished "$id" &&
    { [ ! -e "$STATE/.pause-resume-failed-$id" ] || [ "$(age_of "$STATE/.pause-resume-failed-$id")" -ge 120 ]; }
}

# Log each completed replay, retain the last refusal for the stall scanner,
# and deliver successful launches through the ordinary success wake.
collect_spawn_retry_results() {
  local result id outcome reason
  for result in "$STATE"/.spawn-retry-result-*; do
    [ -f "$result" ] || continue
    id=${result##*/.spawn-retry-result-}
    {
      IFS= read -r outcome || continue
      IFS= read -r reason || :
    } < "$result"
    case "$outcome" in
      'check: '*) reason=$outcome ;;  # A successful replay left by an older watcher.
      *)
        triage_log "deferred launch replay of $id: $outcome"
        if [ -z "$reason" ]; then
          # A replay observation is separate from the spawner's wait record:
          # diagnosis must not change its retry schedule or admission owner.
          mv -f -- "$result" "$STATE/.spawn-retry-failure-$id" || return 1
          continue
        fi ;;
    esac
    fm_wake_append check "spawn-deferred-$id" "$reason" || return 1
    [ ! -e "$CONFIG/fleet-ledger" ] || printf '%s\n' '{}' | FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG \
      "$SCRIPT_DIR/fm-fleet-ledger.sh" entity task.dispatch_wait "$id" >/dev/null 2>&1 || true
    rm -f -- "$result" || return 1
    [ -z "$reason" ] || fm_obligation_wake "$reason"
  done
}

# A validation in progress has no branch-ready result to hand off. Reuse the
# existing readiness gate; acceptance and merge authority still belong to main.
# Land a ready local-only result whose task carries yolo=on without a primary
# turn, when this home opts in: config/auto-land holding "on", or FM_AUTO_LAND=1.
# fm-merge-local.sh keeps every gate (the reviewed head, captain holds, a clean
# rebase and the audience checks). One background attempt per head keeps the
# watcher pass short; state/.auto-land-<task> records "<head> <state> [<start>]",
# and a refusal stays in front of the primary through the result's notice.
auto_land_enabled() {
  local value=${FM_AUTO_LAND:-}
  if [ -z "$value" ] && [ -f "$CONFIG/auto-land" ]; then IFS= read -r value < "$CONFIG/auto-land" || :; fi
  case "$value" in 1|on|yes|true) return 0 ;; *) return 1 ;; esac
}

auto_land_start() {  # <task> <ready head>
  local id=$1 tip=$2 meta="$STATE/$1.meta" marker="$STATE/.auto-land-$1" old='' state='' started=''
  [ "$(fm_meta_get "$meta" yolo)" = on ] || return 0
  # An open primary action on the task, such as a requested independent
  # review, is a decision still pending; the result stays with the primary
  # until that action is resolved.
  fm_local_review_open_action "$STATE" "$id" && return 0
  if [ -f "$marker" ]; then read -r old state started < "$marker" || :; fi
  if [ "$old" = "$tip" ]; then
    case "$state" in
      75) ;; # A review opened during the attempt and has now cleared.
      running)
        [[ $started =~ ^[0-9]+$ ]] && [ "$(($(date +%s) - started))" -lt 900 ] && return 0 ;;
      *) return 0 ;;
    esac
  fi
  printf '%s running %s\n' "$tip" "$(date +%s)" > "$marker" || return 1
  # shellcheck disable=SC2016 # The background Bash owns its positional parameters.
  env FM_AUTOMATIC_LOCAL_LANDING=1 FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    ${FM_DATA_OVERRIDE:+"FM_DATA_OVERRIDE=$FM_DATA_OVERRIDE"} \
    nohup bash -c '"$1" --expect-head "$2" "$3" > "$4.log" 2>&1; printf "%s %s\n" "$2" "$?" > "$4"' _ \
    "${FM_MERGE_LOCAL_BIN:-$SCRIPT_DIR/fm-merge-local.sh}" "$tip" "$id" "$marker" </dev/null >/dev/null 2>&1 &
  triage_log "automatic landing started: $id ${tip:0:12}"
}

local_review_tick() {
  local record id work generation
  for record in "$STATE"/local-reviews/*.json; do
    [ -f "$record" ] && [ ! -L "$record" ] || continue
    id=${record##*/}; id=${id%.json}
    [ -f "$STATE/$id.meta" ] || continue
    watcher_poll_progress
    # The review can be the very condition a delivery worker is waiting for.
    fm_task_notice_paused "$id" && continue
    fm_meta_get "$STATE/$id.meta" spawn_gen generation
    [ -n "$generation" ] || continue
    work=$(jq -er --arg gen "$generation" '
      if ((.returns // []) | length > 0) then "changes"
      elif .generation != $gen then
        if .verdict == "changes" and (.released == true or .release_started == true) and .processed != true
        then "changes" else empty end
      elif has("pending_hold") then "link"
      elif .processed != true and .verdict != null then .verdict
      else empty end' "$record") || continue
    case "$work" in
      link|approve) local_review_reconcile "$id" ;;
      changes)
        if ! pause_operation_running "$STATE/.watch-pause-$id.lock"; then
          pause_operation_start "$id" '' local_review_reconcile
        fi ;;
    esac
  done
}

local_review_reconcile() {
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    fm_run_timed 20 bash "$SCRIPT_DIR/fm-local-review.sh" --reconcile "$1" ||
    triage_log "independent review reconciliation deferred: $1"
}

auto_land_refusal() {  # <task> -> why the automatic landing of its current head failed
  local marker="$STATE/.auto-land-$1" tip state line
  [ -f "$marker" ] && read -r tip state _ < "$marker" || return 1
  case "$state" in ''|running|0|75) return 1 ;; esac
  line=$(grep -Ei 'refus|error|conflict|cannot' "$marker.log" 2>/dev/null | tail -n 1) || line=
  [ -n "$line" ] || line=$(tail -n 1 "$marker.log" 2>/dev/null) || line=
  printf 'automatic landing of %s refused (exit %s): %s\n' "${tip:0:12}" "$state" "$(printf '%s' "$line" | tr -d '\r' | cut -c1-200)"
}

ready_local_result() {  # <task> [now]
  local id=$1 meta="$STATE/$1.meta" project wt branch last tip base memo key verdict reuse now=${2:-}
  local brief_dir="${FM_DATA_OVERRIDE:-${DATA:-$FM_HOME/data}}/$1" content=''
  last=$(last_status_line "$STATE/$id.status")
  [ "$(status_line_verb "$last")" = 'done' ] || return 1
  [ -f "$meta" ] && [ "$(fm_meta_get "$meta" mode)" = local-only ] &&
    [ "$(fm_meta_get "$meta" kind)" = ship ] || return 1
  case "$(fm_meta_get "$meta" forge)" in ''|none) ;; *) return 1 ;; esac
  last=$(status_current_line "$STATE/$id.status" ship)
  [ "$(status_line_verb "$last")" = 'done' ] || return 1
  [ -z "$(status_own_open_decisions "$STATE/$id.status")" ] || return 1
  branch=$(fm_meta_get "$meta" branch)
  branch=${branch:-fm/$id}
  project=$(fm_meta_get "$meta" project)
  wt=$(fm_meta_get "$meta" worktree)
  [ -d "$project" ] && [ -d "$wt" ] || return 1
  # shellcheck source=bin/fm-secondmate-parent-lib.sh
  . "$SCRIPT_DIR/fm-secondmate-parent-lib.sh"
  fm_secondmate_parent_returns_project "$FM_HOME" "$project" && return 1
  tip=$(git -C "$project" rev-parse --verify "refs/heads/$branch" 2>/dev/null) || return 1
  [ "$(git -C "$wt" rev-parse --verify HEAD 2>/dev/null)" = "$tip" ] || return 1
  # A cached acceptance can outlive a later review decision.
  fm_local_review_landing_check "$SCRIPT_DIR" "$STATE" "$id" "$tip" >/dev/null 2>&1 || return 1
  # shellcheck source=bin/fm-tangle-lib.sh
  . "$SCRIPT_DIR/fm-tangle-lib.sh"
  base=$(fm_meta_get "$meta" base_branch)
  [ -n "$base" ] || base=$(fm_default_branch "$project") || return 1
  git -C "$project" rev-parse --verify "refs/heads/$base" >/dev/null 2>&1 || return 1
  git -C "$project" merge-base --is-ancestor "$tip" "refs/heads/$base" 2>/dev/null && return 1
  # The acceptance check costs from 0.4 to 2 s under load, and every poll
  # repeats it for each unlanded result. Reuse its verdict while the named
  # head, the status line, the brief and its acceptance record are unchanged.
  # Inputs it reads elsewhere, such as a reassignment destination or a
  # delivered notice, count again after FM_READY_ACCEPT_REUSE_SECS (900).
  memo="$STATE/.ready-accept-$id"
  key="$tip $last"$'\n'$(cksum "$brief_dir/brief.md" "$brief_dir/acceptance.json" 2>/dev/null)
  reuse=${FM_READY_ACCEPT_REUSE_SECS:-900}
  case "$reuse" in ''|*[!0-9]*) reuse=900 ;; esac
  [ -n "$now" ] || now=$(date +%s)
  [ ! -f "$memo" ] || IFS= read -r -d '' content < "$memo" || :
  verdict=${content%%$'\n'*}
  if [ "${content#*$'\n'}" = "$key" ] && [[ $verdict =~ ^([0-9]+)\ ([01])$ ]] &&
    [ "$((now - BASH_REMATCH[1]))" -ge 0 ] && [ "$((now - BASH_REMATCH[1]))" -lt "$reuse" ]; then
    verdict=${BASH_REMATCH[2]}
  else
    # shellcheck source=bin/fm-dod-lib.sh
    . "$SCRIPT_DIR/fm-dod-lib.sh"
    verdict=1
    fm_dod_accept_ship_done ship local-only "$wt" "$project" "$last" "$STATE" "$id" "$meta" >/dev/null 2>&1 || verdict=0
    printf '%s %s\n%s' "$now" "$verdict" "$key" > "$memo" 2>/dev/null || rm -f -- "$memo"
  fi
  [ "$verdict" = 1 ] || return 1
  printf '%s\n' "$tip"
}

# A queued row with no brief is never launched by itself. Once it has stood unbriefed
# with a free lane for FM_UNBRIEFED_GRACE_SECS (default 120, so the add-then-brief
# sequence of one turn raises nothing), print the actionable cause for the ready-work
# notice; the obligation owns repeats. State: state/.unbriefed-seen-<id> holds the
# first-seen epoch and is removed once the row is briefed, launched or not queued.
# A task queued after the general pause began may serve the current course,
# which the pause pre-approves (data/captain-shared.md), but every launch
# path skips a paused row, so nothing showed it to the primary: on 12 Dec two
# P0 root tasks sat queued and unseen. Tell the primary once per such task;
# rows that predate the pause stay quiet. State: state/.pause-arrival-<id>.
paused_arrival_notice_due() {  # <data-dir> <task-id>
  local since created
  [ ! -e "$STATE/.pause-arrival-$2" ] || return 1
  IFS= read -r since < "$STATE/.pause-general" 2>/dev/null || return 1
  [[ "$since" =~ ^[0-9]+$ ]] || return 1
  : > "$STATE/.pause-arrival-$2" || return 1
  [ -f "$1/$2/creation.json" ] && created=$(stat_mtime "$1/$2/creation.json") || return 1
  [[ "$created" =~ ^[0-9]+$ ]] && [ "$created" -gt "$since" ] || return 1
  printf '%s\n' "check: $2 was queued during the general pause, so it stays paused and unlaunched; if it serves the current course, admit it through bin/fm-pause-general.sh, otherwise leave it paused"
}

unbriefed_notice_due() {  # <task-id> <now>
  local seen="$STATE/.unbriefed-seen-$1" first grace=${FM_UNBRIEFED_GRACE_SECS:-120}
  case "$grace" in ''|*[!0-9]*) grace=120 ;; esac
  first=$(cat "$seen" 2>/dev/null || true)
  case "$first" in ''|*[!0-9]*) printf '%s\n' "$2" > "$seen" || true; first=$2 ;; esac
  [ "$(($2 - first))" -ge "$grace" ] || return 1
  printf '%s\n' "no brief yet, so autodispatch skips it (write it with bin/fm-brief.sh, or hold the row if it is not for dispatch)"
}

# Lifting the general pause (bin/fm-pause-general.sh off) resumes each worker
# it parked, one per tick and only while capacity admits it; this runs before
# new launches so resumed work is not starved by them.
pause_park_cause_release() {  # <parked-record> <task> <reason>
  local tmp
  tmp=$(mktemp "$1.XXXXXX") || return 1
  grep -v '^park_cause=general-pause$' "$1" > "$tmp" || true
  mv -f -- "$tmp" "$1" || { rm -f -- "$tmp"; return 1; }
  rm -f -- "$STATE/.pause-resume-failed-$2"
  triage_log "general pause lifted: $2 stays parked for $3"
}

# A resume that plan alignment refuses waits for a new verdict, not a timer.
# Verdicts and plan changes are written to the work controls file, so the
# next attempt follows a change to it. On 8 Dec four remote host workers retried
# every two to four minutes for three hours, 211 refusals, each taking the
# work lock the ready-work view needed.
pause_alignment_refused() {  # <task>
  local marker="$STATE/.alignment-refused-$1" controls="${FM_DATA_OVERRIDE:-$FM_HOME/data}/work-structure.json"
  [ -f "$marker" ] || return 1
  if [ "$controls" -nt "$marker" ]; then
    rm -f -- "$marker"
    return 1
  fi
}

pause_alignment_record() {  # <task> <resume-output>
  case "$2" in *'"plan_alignment"'*) : > "$STATE/.alignment-refused-$1" ;; esac
}

pause_resume_tick() {
  local parked task last verb cause denied='' data="${FM_DATA_OVERRIDE:-$FM_HOME/data}" series="$STATE/.watch-general-resume.lock"
  for parked in "$STATE"/.pause-resume-failed-* "$STATE"/.alignment-refused-*; do
    [ -e "$parked" ] || continue
    task=${parked##*/.pause-resume-failed-}; task=${task##*/.alignment-refused-}
    [ -f "$STATE/$task.meta" ] || rm -f -- "$parked"
    [[ $parked != */.pause-resume-failed-* ]] || [ -f "$STATE/$task.parked" ] || rm -f -- "$parked"
  done
  pause_operation_running "$series" && return 0
  for parked in "$STATE"/*.parked; do
    fm_task_parking_confirmed "$parked" || continue
    watcher_poll_progress
    fm_meta_get "$parked" park_cause cause
    [ "$cause" = general-pause ] || continue
    task=${parked##*/}; task=${task%.parked}
    fm_general_pause_applies "$STATE" "$task" && continue
    pause_operation_running "$STATE/.watch-pause-$task.lock" && continue
    # Without its task record the resume is refused forever; keep the parked record.
    [ -f "$STATE/$task.meta" ] || { pause_park_cause_release "$parked" "$task" 'no task record'; continue; }
    task_lifecycle_busy "$task" && continue
    # Only work the pause interrupted comes back. A worker that had finished
    # or declared its own wait stays parked under that wait: the ordinary
    # resume owns it, and closure owns a finished one. Resuming them opened
    # idle panes, and refused resumes retried every two minutes forever.
    last=$(status_last_phase_line "$STATE/$task.status")
    status_line_verb "$last" verb
    case "$verb" in
      done|failed) pause_park_cause_release "$parked" "$task" "finished ($verb)"; continue ;;
    esac
    if status_worker_wait_can_park "$STATE/$task.status" "$last" 0; then
      pause_park_cause_release "$parked" "$task" "its own wait ($verb)"; continue
    fi
    # A failed resume waits two minutes before its retry so it never starves the rest.
    [ ! -e "$STATE/.pause-resume-failed-$task" ] || [ "$(age_of "$STATE/.pause-resume-failed-$task")" -ge 120 ] || continue
    # A backlog hold outlives the general pause, and its owner lifts it.
    if pause_backlog_hold "$task"; then
      pause_park_cause_release "$parked" "$task" 'its backlog hold'; continue
    fi
    if pause_alignment_refused "$task"; then
      resume_wait_observe "$task" general-pause 'resume refused by control-plane alignment' || return 1
      continue
    fi
    if [ -n "$denied" ]; then
      resume_wait_observe "$task" general-pause "$denied" || return 1
      continue
    fi
    if ! capture_check_diagnostic=1 watcher_capacity_query --admit --task-brief "$data/$task/brief.md"; then
      denied=${FM_CHECK_RESULT:-capacity verdict unavailable}
      resume_wait_observe "$task" general-pause "$denied" || return 1
      continue
    fi
    pause_operation_start "$task" "$series" pause_general_resume "$last"
    pause_general_dispatched=1
    return 0
  done
}

pause_general_resume() {
  local task=$1 last=$2 parked="$STATE/$1.parked" failed="$STATE/.pause-resume-failed-$1"
  [ -f "$STATE/$task.meta" ] && ! task_lifecycle_busy "$task" &&
    ! fm_general_pause_applies "$STATE" "$task" &&
    fm_task_parking_confirmed "$parked" &&
    [ "$(fm_meta_get "$parked" park_cause)" = general-pause ] &&
    [ "$(status_last_phase_line "$STATE/$task.status")" = "$last" ] || return 0
  [ ! -e "$failed" ] || [ "$(age_of "$failed")" -ge 120 ] || return 0
  pause_resume_worker "$task" general-pause
}

pause_resume_worker() {  # <task> <park-cause>
  local task=$1 cause=$2 failed="$STATE/.pause-resume-failed-$1" output rc=0
  # Keep a full-pool retry with the watcher that owns the parked task's order.
  output=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_ARCHIVE_RESUME_QUEUE_OWNER=watch bash "$SCRIPT_DIR/fm-control.sh" "$task" resume 2>&1) || rc=$?
  if [ "$rc" = 0 ]; then
    rm -f -- "$failed"
    clear_resume_wait "$task" || return 1
    triage_log "resumed parked task: $task ($cause)"
    return 0
  fi
  resume_wait_observe "$task" "$cause" "${output:-resume exited with status $rc without a diagnostic}" --exit-status "$rc" || return 1
  case "$cause:$rc" in codex-weekly-quota:75|codex-weekly-quota:78) return "$rc" ;; esac
  : > "$failed" || return 1
  pause_alignment_record "$task" "$output"
  output=$(printf '%s\n' "$output" | awk '/^error:/ {print; exit}' | cut -c1-200)
  triage_log "resume of parked task $task ($cause) failed${output:+ ($output)}; retrying in two minutes"
  [ "$cause" = general-pause ] || return "$rc"
}

# Queue primary obligations before capacity admission. Replay deferred and
# fresh dispatches in the same order, leaving admission to fm-spawn.sh.
# Keep why the spawn refused in the wait so its owner can act on the cause
# rather than on an exit code: its last error line, else its last line (a
# failed spawn may report its own cleanup after the error).
# The queue projection can predate a concurrent spawn. The native task record
# or a live per-task spawn owner is stronger evidence until that attempt ends.
ready_dispatch_in_progress() {  # <task>
  local owner
  [ ! -f "$STATE/$1.meta" ] || return 0
  fm_lock_read_value owner "$STATE/.spawn-$1.lock/pid"
  { [ -n "$owner" ] && fm_pid_alive "$owner"; } || [ -f "$STATE/$1.meta" ]
}

# Dispatch eligibility comes from the ready view. Admission only supplies the
# cause, so a full or unavailable machine never interrupts the clock.
ready_stall_scan() {  # <rows tsv> <data dir> <capacity cause> <replay blocker> <active replay> <task denials>
  local rows=$1 data=$2 capacity=$3 blocker=$4 active_replay=$5 denials=$6 verdict
  local id task_state task_kind cause blocked_by='' replay_failure observed='' attempt
  while IFS=$'\t' read -r id task_state task_kind; do
    [ -n "$id" ] && [ "$task_state" = queued ] && [ -f "$data/$id/brief.md" ] || continue
    [ ! -f "$STATE/$id.meta" ] || continue
    # The course pause takes a task out of the eligible set. Its arrival
    # has a separate notice. Exempt tasks still accrue admission time.
    fm_general_pause_applies "$STATE" "$id" && continue
    if fm_dispatch_explicit_order "$id" "$task_kind" "$data/$id/brief.md" &&
      ! fm_dispatch_wait_has_request "$STATE/$id.spawn-deferred"; then
      continue
    fi
    cause=
    if fm_dispatch_wait_read "$id"; then
      case "$FM_DISPATCH_WAIT_KIND" in permission|dependency) continue ;; esac
      cause=$FM_DISPATCH_WAIT_REASON
    fi
    replay_failure=
    if [ -f "$STATE/$id.spawn-deferred" ] && [ -f "$STATE/.spawn-retry-failure-$id" ]; then
      IFS= read -r replay_failure < "$STATE/.spawn-retry-failure-$id" || :
    fi
    [ -n "$cause" ] || { IFS= read -r cause < "$STATE/$id.spawn-deferred.reason"; } 2>/dev/null || :
    [ -n "$cause" ] || { IFS= read -r cause < "$STATE/.autodispatch-failed-$id"; } 2>/dev/null || :
    cause=${replay_failure:-$cause}
    # A current per-task verdict supersedes a previous dispatch attempt.
    if [[ $denials == *$'\n'"$id"$'\t'* ]]; then
      verdict=${denials#*$'\n'"$id"$'\t'}
      cause=${verdict%%$'\n'*}
    fi
    attempt=
    if [ -z "$cause" ] && { [ "$id" = "$active_replay" ] || ready_dispatch_in_progress "$id"; }; then
      attempt='launch attempt is in progress'
    fi
    if [ "$id" = "$blocker" ]; then
      cause=${cause:-${attempt:-${capacity:-saved launch in progress}}}
      blocked_by="waiting behind $id: $cause"
    else
      cause=${blocked_by:-${cause:-${attempt:-${capacity:-no recorded launch verdict}}}}
    fi
    [ ! -f "$STATE/$id.meta" ] || continue
    observed="$observed$id"$'\t'"${cause//$'\n'/ }"$'\n'
  done <<< "$rows"
  if [ -n "$observed" ] || [ -d "$STATE/owned-waits/dispatch" ]; then
    printf '%s' "$observed" | owned_wait dispatch
  fi
}

owned_wait() {
  FM_HOME="$FM_HOME" FM_CONFIG_OVERRIDE="$CONFIG" FM_OWNED_WAIT_SECS="${FM_OWNED_WAIT_SECS:-${FM_READY_STALL_SECS:-900}}" \
    python3 -B "$OWNED_WAIT_SCRIPT" "$STATE" "$@"
}

# A home can be blocked before its first task or resource wait. A linked
# checkout stores its index under the directory named in the .git file.
owned_wait_poll() {
  [ "$SECONDS" -ge "${OWNED_WAIT_NEXT_POLL:-0}" ] || return 0
  OWNED_WAIT_NEXT_POLL=$((SECONDS + 30))
  if [ -d "$STATE/owned-waits" ] || [ -e "$FM_HOME/.git/index.lock" ] || [ -f "$FM_HOME/.git" ] ||
    compgen -G "${FM_TEST_LOCK_DIR:-/tmp}/firstmate-testrun-*.root" >/dev/null ||
    [ -n "${FM_GOVERNOR_DIR:-}" ] ||
    compgen -G "${FM_TEST_LOCK_DIR:-/tmp}/firstmate-governor-*/units/*.json" >/dev/null; then
    owned_wait_pages
  fi
}

owned_wait_pages() (
  local pages key detail previous_key classification message rc lock="$STATE/.owned-wait-pages.lock"
  fm_lock_try_acquire "$lock" || return 0
  trap 'fm_lock_release "$lock"' EXIT
  pages=$(owned_wait pages "$@") || return 1
  [ -n "$pages" ] || return 0
  mkdir -p -- "$STATE/owned-waits/paged" || return 1
  while IFS=$'\t' read -r key detail previous_key classification; do
    [ ! -e "$STATE/owned-waits/paged/$key" ] || continue
    fm_lock_try_acquire "$FM_WAKE_QUEUE_LOCK" || continue
    rc=0
    if [ ! -e "$STATE/owned-waits/paged/$key" ]; then
      message="check: FIRSTMATE FAULT: $detail. Inspect bin/fm-budgets.py autonomy."
      if [ "$classification" = capacity ]; then
        message="check: $detail. The watcher will retry when admission permits."
      fi
      # A pre-upgrade watcher can have queued the same page before writing its receipt.
      if fm_wake_queued_carries_locked check "$key" ||
        { [ -n "$previous_key" ] && [ "$previous_key" != - ] && fm_wake_queued_carries_locked check "$previous_key"; } ||
        fm_wake_append_locked check "$key" "$message" try; then
        if : > "$STATE/owned-waits/paged/$key"; then
          case "$key" in firstmate-fault:ready-stall:*|firstmate-fault:ready-work-view:*) captain_fault_notice "$detail" ;; esac
        else
          rc=1
        fi
      else
        rc=$?
      fi
    fi
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    [ "$rc" -eq 0 ] || [ "$rc" -eq 75 ] || return "$rc"
  done <<< "$pages"
)

# A dispatch fault reaches the captain directly through the optional
# notification command, not only through the primary's wake: on 8 Dec the
# primary read a stopped dispatch as routine for half an hour and told no one.
# The notice runs detached so a slow command never lengthens the watcher pass.
captain_fault_notice() {  # <text>
  nohup python3 "$SCRIPT_DIR/fm-captain-notice.py" --home "$FM_HOME" --kind fault \
    --title "$1" </dev/null >/dev/null 2>&1 &
}

# A broken ready view is itself a wait owned by Firstmate.
ready_work_view_failed() {  # <reason>
  triage_log "ready-work view unavailable: $1"
  owned_wait observe dispatch-view ready-work-view ready-work-view "$1" || return 1
  owned_wait_pages dispatch
}

watcher_ready_backlog_changed() {
  local observed='' marker="$STATE/.watch-ready-backlog"
  [ "$WATCH_BACKLOG_LIVE" = 0 ] || return 0
  [ -n "$WATCH_BACKLOG_SIG" ] || return 1
  [ ! -L "$marker" ] && [ ! -d "$marker" ] || return 0
  if ! { IFS= read -r observed < "$marker"; } 2>/dev/null; then
    # An upgrade has no prior generation to compare. Adopt the first input
    # as the baseline and let the ordinary ready ordering observe its rows.
    watcher_write_memo "$marker" "$WATCH_BACKLOG_SIG"
    return 1
  fi
  [ "$observed" != "$WATCH_BACKLOG_SIG" ]
}

ready_work_tick() {
  local delivery_event delivery_verb
  local now capacity free=0 row_free capacity_read=0 rows marker reason launched failed left id task_state task_kind rc out stop=0 fmark result cause paused=0 unbriefed='' failed_seen=''
  local data="${FM_DATA_OVERRIDE:-$FM_HOME/data}" previous next obligation pending='' pending_read=0 key observed_obligations='' old_result prior queued_ids capacity_cause=''
  local service=${1:-poll} launches='' deferred_due view_code retry_at=0 probed_at=0 probe_owner
  local order_revision implementation_wait uncovered_implementation_wait quota_resume_tasks='' can_resume_quota=0 delivery_mode
  local denials=$'\n'
  local replay_blocker='' SPAWN_RETRY_TASK='' arrival resuming=0
  collect_spawn_retry_results || return 1
  # An admitted general-pause resume takes precedence over launches. Keep
  # observing ready rows while that resume has the dispatch position.
  if [ "${pause_general_dispatched:-0}" = 1 ] || pause_operation_running "$STATE/.watch-general-resume.lock"; then
    resuming=1
    stop=1
  fi
  now=$(date +%s)
  if [ -n "${WATCHER_STAGE_OWNER:-}" ] && [ -r "$STATE/.watch-ready-probe" ]; then
    read -r probe_owner probed_at retry_at < "$STATE/.watch-ready-probe" || :
    if [ "$probe_owner" != "$WATCHER_STAGE_OWNER" ] ||
      ! [[ "$probed_at:$retry_at" =~ ^[0-9]{1,12}:[0-9]{1,12}$ ]]; then
      probed_at=0 retry_at=0
    fi
  fi
  [ "$now" -ge "$retry_at" ] || return 0
  if [ "$retry_at" -eq 0 ] && [ "$((now - probed_at))" -lt 30 ] &&
    ! watcher_ready_backlog_changed; then
    # A deferred launch that could start now must observe recovered capacity
    # on every watcher poll, and a finished background launch is reported and
    # followed at once. Otherwise keep the ordinary ready-work probe throttled.
    # The full probe costs hundreds of processes, so a deferral counts only
    # when the pass below could replay it: the general pause does not cover
    # its task and its wait schedule admits a retry.
    deferred_due=0
    for fmark in "$STATE"/*.spawn-deferred "$STATE"/.ready-launch-result-*; do
      [ -f "$fmark" ] || continue
      if [[ $fmark == *.spawn-deferred ]]; then
        id=${fmark##*/}; id=${id%.spawn-deferred}
        fm_general_pause_applies "$STATE" "$id" && continue
        fm_dispatch_wait_may_retry "$id" || continue
      fi
      deferred_due=1
      break
    done
    [ "$deferred_due" = 1 ] || return 0
  fi
  [ -z "${WATCHER_STAGE_OWNER:-}" ] || watcher_write_memo "$STATE/.watch-ready-probe" "$WATCHER_STAGE_OWNER $now 0"
  local_review_tick
  if [ "$service" != rearm ] && [ -s "$data/secondmates.md" ] && [ ! -e "$FM_HOME/.fm-secondmate-home" ] &&
    [[ $(< "$data/secondmates.md") = *" (host:"* ]]; then
    FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
      "$SCRIPT_DIR/fm-remote-land.sh" --tick </dev/null >/dev/null 2>&1 &
  fi
  marker="$STATE/.ready-work-wake"
  if ! rows=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    bash "$SCRIPT_DIR/fm-tasks-axi.sh" work continuations --poll 2>/dev/null); then
    cause=$(jq -r 'if type == "object" then "\(.code // "error"): \(.message // "")" else empty end' <<< "$rows" 2>/dev/null) || cause=
    view_code=${cause%%:*}
    # Give a transient owner transaction another ordinary poll without
    # sleeping inside this one or creating a second launch process.
    if [ "$view_code" = busy ] && [ -n "${WATCHER_STAGE_OWNER:-}" ]; then
      watcher_write_memo "$STATE/.watch-ready-probe" "$WATCHER_STAGE_OWNER 0 $(($(date +%s) + 5))"
    fi
    ready_work_view_failed "${cause:-no readable answer}" || return 1
    return 0
  fi
  fm_primary_backlog_tick "$rows" || triage_log 'primary work projection unavailable'
  fm_primary_hold_review_tick || triage_log 'external hold review unavailable'
  order_revision=$(jq -r '.dispatch_revision // empty' <<< "$rows") || return 1
  implementation_wait=$'\n'$(jq -r '(.implementation_wait // {}) | keys[]' <<< "$rows")$'\n' || return 1
  uncovered_implementation_wait=$(jq -r '.uncovered_implementation_wait[]?' <<< "$rows") || return 1
  if ! rows=$(jq -r '.tasks[] | [.id, .state, .kind] | @tsv' <<< "$rows"); then
    ready_work_view_failed 'unreadable answer' || return 1
    return 0
  fi
  if [ -e "$STATE/owned-waits/dispatch-view/ready-work-view" ]; then
    owned_wait clear dispatch-view ready-work-view || return 1
  fi
  for fmark in "$STATE"/.autodispatch-lock-*; do
    [ -f "$fmark" ] || continue
    id=${fmark##*/.autodispatch-lock-}
    if ! printf '%s\n' "$rows" | awk -F '\t' -v id="$id" '$1 == id && $2 == "queued" { found=1 } END { exit !found }'; then
      rm -f -- "$fmark" || return 1
    fi
  done
  # A saved launch whose task is no longer queued here (blocked, finished,
  # moved or removed) is never retried, yet its marker kept the full ready-work
  # probe running on every poll. If the task becomes ready again, autodispatch
  # launches it from its brief.
  queued_ids=$'\n'$(awk -F '\t' '$2 == "queued" { print $1 }' <<< "$rows")$'\n'
  for fmark in "$STATE"/*.spawn-deferred; do
    [ -f "$fmark" ] || continue
    id=${fmark##*/}; id=${id%.spawn-deferred}
    [ ! -f "$STATE/$id.meta" ] || continue
    # Keep the original order while a newer plan or scope awaits its review.
    [[ $implementation_wait != *$'\n'"$id"$'\n'* ]] || continue
    [[ $queued_ids == *$'\n'"$id"$'\n'* ]] || rm -f -- "$fmark" "$fmark.reason" || return 1
  done
  for fmark in "$STATE"/.spawn-retry-failure-*; do
    [ -f "$fmark" ] || continue
    id=${fmark##*/.spawn-retry-failure-}
    [ -f "$STATE/$id.spawn-deferred" ] || rm -f -- "$fmark" || return 1
  done
  previous=$(cat "$marker" 2>/dev/null || true)
  next=; reason=
  # These tasks cannot launch, but their unowned prerequisites need the primary
  # independently of worker capacity. The same queue key owns the later reminder.
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    fm_task_notice_paused "$id" && continue
    obligation="plan:$id"
    result="$id awaits an implementation plan or independent review: commission the missing work per firstmate-planning, record the review verdict, or hold the row"
    fm_obligation_observe "ready-plan-$id" ready-work "$obligation" "$result" '' "$id" || return 1
    observed_obligations="$observed_obligations plan-$id"
    next=${next:+"$next"$'\n'}$obligation
    [[ $'\n'"$previous"$'\n' == *$'\n'"$obligation"$'\n'* ]] && continue
    if [ "$pending_read" -eq 0 ]; then
      pending=$(fm_wake_queued_keys check) || return 1
      pending_read=1
    fi
    key="obligation:ready-plan-$id"
    [[ $'\n'"$pending"$'\n' == *$'\n'"$key"$'\n'* ]] && continue
    reason="check: ready work for the primary: $result"
    fm_wake_append check "$key" "$reason" || return 1
  done <<< "$uncovered_implementation_wait"
  while IFS=$'\t' read -r id task_state task_kind; do
    [ "$task_state" = in_flight ] || continue
    # Read the latest event in this shell. Paused rows can dominate the
    # fleet, and forking the watcher for each of them stalled the poll.
    [ -f "$STATE/$id.meta" ] || continue
    fm_meta_get "$STATE/$id.meta" mode delivery_mode
    [ "$delivery_mode" = local-only ] || continue
    watcher_poll_progress
    _fm_status_latest_line_into '' "$STATE/$id.status" delivery_event
    status_line_verb "$delivery_event" delivery_verb
    [ "$delivery_verb" = 'done' ] || continue
    # Recheck inside the result probe before considering a landing.
    result=$(ready_local_result "$id" "$now") || continue
    obligation="result:$id:$result"
    result="$id (review it before new dispatch: check acceptance, merge authority and current holds, then land it with fm-merge-local.sh or return it to its owner)"
    prior=
    [[ $'\n'"$previous"$'\n' != *$'\n'"$obligation"$'\n'* ]] || prior=$marker
    observed_obligations="$observed_obligations result-$id"
    fm_general_pause_applies "$STATE" "$id" && continue
    if auto_land_enabled; then
      auto_land_start "$id" "${obligation##*:}" || return 1
      # A refusal is a new notice for the primary, not the same unread result.
      if fmark=$(auto_land_refusal "$id"); then
        result="$id ($fmark; resolve the cause or return it to its owner)"
        obligation="$obligation:auto-land-refused"
      fi
    fi
    fm_obligation_observe "ready-result-$id" result "$obligation" "$result" "$prior" "$id" || return 1
    next=${next:+"$next"$'\n'}$obligation
    [[ $'\n'"$previous"$'\n' == *$'\n'"$obligation"$'\n'* ]] && continue
    # If the previous watcher stopped after queueing but before writing the
    # marker, the pending wake already owns this continuation.
    # Bash 3.2 counts a bare `local pending` as set, so a flag, not ${pending+x}, says it was read.
    if [ "$pending_read" -eq 0 ]; then
      pending=$(fm_wake_queued_keys check) || return 1
      pending_read=1
    fi
    key="ready-work:primary:$obligation"
    [[ $'\n'"$pending"$'\n' == *$'\n'"$key"$'\n'* ]] && continue
    reason="check: ready work for the primary: $result"
    fm_wake_append check "$key" "$reason" || return 1
  done <<< "$rows"
  for old_result in "$STATE"/.obligation-ready-result-* "$STATE"/.obligation-ready-brief-* "$STATE"/.obligation-ready-plan-*; do
    [ -f "$old_result" ] || continue
    id=${old_result##*/.obligation-ready-}
    case " $observed_obligations " in *" $id "*) ;; *) fm_obligation_clear "ready-$id" || return 1 ;; esac
  done
  for old_result in "$STATE"/.ready-accept-*; do
    [ -f "$old_result" ] || continue
    id=${old_result##*/.ready-accept-}
    [[ $'\n'"$rows"$'\n' == *$'\n'"$id"$'\t'in_flight$'\n'* ]] || rm -f -- "$old_result" || return 1
  done
  watcher_poll_progress
  launched=; failed=; left=
  for fmark in "$STATE"/.ready-launch-result-*; do
    [ -f "$fmark" ] || continue
    id=${fmark##*/.ready-launch-result-}
    case "$(cat "$fmark" 2>/dev/null)" in
      launched) launched="$launched $id" ;;
      failed) failed="$failed $id" ;;
    esac
    rm -f -- "$fmark" || return 1
  done
  # A general pause (fm-autodispatch.sh --pause) launches, replays and reports nothing.
  fm_autodispatch_paused "$STATE" && paused=1
  if [ "$paused" -eq 0 ] && fm_codex_weekly_is "$STATE" available; then can_resume_quota=1; fi
  while IFS=$'\t' read -r id task_state task_kind; do
    [ "$paused" -eq 0 ] || break
    if [ "$resuming" -eq 0 ] && [ "$task_state" = in_flight ] && backlog_blocked_resume_due "$id"; then
      launches="$launches unblocked:$id"
      continue
    fi
    if [ "$task_state" = in_flight ] && [ "$can_resume_quota" = 1 ] && codex_weekly_resume_due "$id"; then
      quota_resume_tasks="${quota_resume_tasks:+$quota_resume_tasks, }$id"
      if [ "$stop" -eq 0 ]; then
        launches="$launches resume:$id"
        stop=1
      fi
      continue
    fi
    [ "$task_state" = queued ] || continue
    ready_dispatch_in_progress "$id" && continue
    watcher_poll_progress
    if fm_general_pause_applies "$STATE" "$id"; then
      # Most paused rows were already seen: decide that without a subshell.
      if [ ! -e "$STATE/.pause-arrival-$id" ] && arrival=$(paused_arrival_notice_due "$data" "$id"); then
        fm_wake_append check "pause-arrival-$id" "$arrival" || return 1
      fi
      continue
    fi
    fm_dispatch_wait_may_retry "$id" || continue
    if [ -f "$data/$id/brief.md" ] && [ ! -f "$STATE/$id.spawn-deferred" ] &&
      [ ! -f "$STATE/.autodispatch-lock-$id" ] && [ ! -f "$STATE/.autodispatch-failed-$id" ] &&
      fm_dispatch_explicit_order "$id" "$task_kind" "$data/$id/brief.md"; then
      if ! declare -F fm_brief_task_content_valid >/dev/null; then
        # shellcheck source=bin/fm-dod-lib.sh
        . "$SCRIPT_DIR/fm-dod-lib.sh"
      fi
      if ! fm_brief_task_placeholders_present "$data/$id/brief.md" && fm_brief_task_content_valid "$data/$id/brief.md"; then
        fm_dispatch_wait_record "$id" dependency explicit-order "$FM_DISPATCH_EXPLICIT_ORDER" || return 1
        continue
      fi
    fi
    if [ "$stop" -ne 0 ] && [ -f "$data/$id/brief.md" ]; then continue; fi
    if [ -f "$data/$id/brief.md" ] && fm_dispatch_wait_has_request "$STATE/$id.spawn-deferred"; then
      # Only a saved invocation can use the spawner as its capacity check.
      # Do not wait for the bulk report before this row's live reservation.
      if spawn_retry_active; then
        stop=1
        continue
      fi
      row_free=1
    elif [ "$service" = rearm ] && watcher_has_lane_policy && [ -s "$data/$id/brief.md" ]; then
      # In this turn ask the ordinary launcher for its reserved verdict. An
      # aggregate capacity snapshot cannot authorize or reject this request.
      row_free=1
    elif [ -f "$STATE/.pause-general" ] && watcher_has_lane_policy; then
      # The aggregate report always sees the pause. Only the task's own
      # admission check can explain why an exempt launch was refused.
      if ! capture_check_diagnostic=1 watcher_capacity_query --admit --task-brief "$data/$id/brief.md"; then
        cause=${FM_CHECK_RESULT:-capacity verdict unavailable}
        denials+="$id"$'\t'"${cause//$'\n'/ }"$'\n'
        continue
      fi
      row_free=1
    else
      if [ "$capacity_read" -eq 0 ] && watcher_has_lane_policy; then
        capacity_read=1
        capacity=
        if capture_check_diagnostic=1 watcher_capacity_query --json; then
          capacity=$FM_CHECK_RESULT
          free=$(jq -r 'if .verdict.admit then .verdict.free_lanes // 1 else 0 end' <<< "$capacity")
        else
          capacity_cause=${FM_CHECK_RESULT:-capacity verdict unavailable}
        fi
        [[ "$free" =~ ^[0-9]+$ ]] || free=0
        if [ "$free" -eq 0 ] && cause=$(jq -r '.verdict.reasons | join("; ")' <<< "$capacity" 2>/dev/null); then
          for fmark in "$STATE"/*.spawn-deferred; do
            [ -f "$fmark" ] || continue
            fm_dispatch_wait_has_request "$fmark" && continue
            refresh_spawn_deferral_cause "$cause" "$fmark" || return 1
          done
        fi
      fi
      row_free=$free
    fi
    ready_dispatch_in_progress "$id" && continue
    if [ ! -f "$data/$id/brief.md" ]; then
      # Autodispatch only takes briefed work: tell the primary once, after a short grace, that this row waits for its brief.
      # The grace runs from the first sighting; a pass without a free lane
      # withholds the notice but keeps that clock.
      unbriefed="$unbriefed $id"
      cause=$(unbriefed_notice_due "$id" "$now") || continue
      [ "$row_free" -gt 0 ] || continue
      left="${left:+$left$'\n'}$id: $cause"
      continue
    fi
    [ "$stop" -eq 0 ] || continue
    if [ -f "$STATE/$id.spawn-deferred" ]; then
      if watcher_has_lane_policy && [ "$row_free" -le 0 ]; then continue; fi
      result=$(retry_deferred_spawn "$id" "$data/$id/brief.md" "$order_revision") || return 1
      reason=${result:-$reason}
      # A task waiting for home capacity, or whose replay just claimed it, keeps its place.
      if spawn_retry_active || [ ! -f "$STATE/$id.spawn-deferred" ] || spawn_deferral_holds_line "$id"; then
        stop=1
        replay_blocker=$id
      fi
      continue
    fi
    [ "$row_free" -gt 0 ] || continue
    if [ -f "$STATE/.autodispatch-lock-$id" ]; then
      if ! python3 "$SCRIPT_DIR/fm-task-job.py" --autodispatch "$STATE" "$id" "$FM_HOME" "$CONFIG" "$order_revision" ||
        ! python3 "$SCRIPT_DIR/fm-task-job.py" --dispatch "$STATE"; then
        printf '%s\n' 'error: could not start automatic allocation waiter' > "$STATE/.autodispatch-failed-$id"
        rm -f -- "$STATE/.autodispatch-lock-$id"
        failed="$failed $id"
      fi
      continue
    fi
    if [ -f "$STATE/.autodispatch-failed-$id" ]; then
      # Older versions persisted these temporary allocation refusals as fatal.
      case "$(cat "$STATE/.autodispatch-failed-$id" 2>/dev/null)" in
        'error: another Treehouse slot allocation or return is in progress for '*) rm -f -- "$STATE/.autodispatch-failed-$id" ;;
        "error: this home's task set is locked by another spawn;"*) rm -f -- "$STATE/.autodispatch-failed-$id" ;;
        # Older background retries kept a cleanup line in place of the launch
        # error; a launch failure now retries on its dispatch-wait schedule.
        'warning: herdr presentation cleanup could not verify the exact pane;'*|'cleanup: closed endpoint '*)
          rm -f -- "$STATE/.autodispatch-failed-$id" ;;
        # They also kept a refusal the dispatcher had recorded as a wait. Its
        # own schedule, checked above, already admitted this retry.
        'not auto-launchable after waiting for allocation: '*)
          if fm_dispatch_wait_read "$id"; then
            rm -f -- "$STATE/.autodispatch-failed-$id"
          else
            cause=$(cat "$STATE/.autodispatch-failed-$id" 2>/dev/null)
            fm_obligation_observe "ready-failed-$id" ready-work "failed:$id:$cause" \
              "$id (automatic launch failed: $cause; dispatch it manually or hold it)" "" "$id" || return 1
            failed_seen="$failed_seen ready-failed-$id"
            continue
          fi ;;
        *)
          # The failure wake fired once; free lanes with this task still queued stay an obligation.
          cause=$(cat "$STATE/.autodispatch-failed-$id" 2>/dev/null)
          fm_obligation_observe "ready-failed-$id" ready-work "failed:$id:$cause" \
            "$id (automatic launch failed: $cause; dispatch it manually or hold it)" "" "$id" || return 1
          failed_seen="$failed_seen ready-failed-$id"
          continue ;;
      esac
    fi
    launches="$launches $id"
  done <<< "$rows"
  if [ "$paused" -eq 0 ]; then
    for fmark in "$STATE"/*.dispatch-wait; do
      [ -f "$fmark" ] && [ ! -L "$fmark" ] || continue
      id=${fmark##*/}; id=${id%.dispatch-wait}
      if [ -f "$STATE/$id.meta" ]; then
        retire_dispatched_request "$id" || return 1
      elif ! ready_dispatch_in_progress "$id"; then
        if [[ $queued_ids != *$'\n'"$id"$'\n'* ]] && fm_dispatch_wait_read "$id" &&
          [ "$FM_DISPATCH_WAIT_TRIGGER" = explicit-dispatch ]; then
          fm_dispatch_wait_clear "$id" explicit-dispatch || return 1
        elif ! fm_task_notice_paused "$id"; then
          fm_dispatch_wait_publish "$id" >/dev/null || triage_log "dispatch wait notice unavailable for $id"
        fi
      fi
    done
  fi
  # shellcheck disable=SC2086 # Task ids are single words.
  if [ -n "$launches" ] && ! spawn_retry_active; then ready_launch_start "$order_revision" $launches || return 1; fi
  for fmark in "$STATE"/*.spawn-deferred; do
    [ -f "$fmark" ] || continue
    id=${fmark##*/}; id=${id%.spawn-deferred}
    [ -f "$STATE/$id.meta" ] || continue
    retire_dispatched_request "$id" || return 1
  done
  for fmark in "$STATE"/.obligation-ready-failed-*; do
    [ -f "$fmark" ] || continue
    id=${fmark##*/.obligation-}
    case " $failed_seen " in *" $id "*) ;; *) fm_obligation_clear "$id" || return 1 ;; esac
  done
  for fmark in "$STATE"/.autodispatch-failed-*; do
    [ -f "$fmark" ] || continue
    printf '%s\n' "$rows" | cut -f1 | grep -Fxq -- "${fmark##*/.autodispatch-failed-}" || rm -f -- "$fmark"
  done
  for fmark in "$STATE"/.pause-arrival-*; do
    [ -f "$fmark" ] || continue
    id=${fmark##*/.pause-arrival-}
    [[ $queued_ids == *$'\n'"$id"$'\n'* ]] && [ -f "$STATE/.pause-general" ] && continue
    rm -f -- "$fmark"
  done
  for fmark in "$STATE"/.unbriefed-seen-*; do
    [ -f "$fmark" ] || continue
    id=${fmark##*/.unbriefed-seen-}
    case " $unbriefed " in *" $id "*) continue ;; esac
    # A row this pass skipped is still waiting for its brief; on 9 Dec a
    # skipped row restarted its grace and its notice came 7 minutes late.
    [[ $queued_ids == *$'\n'"$id"$'\n'* ]] && [ ! -f "$data/$id/brief.md" ] && continue
    rm -f -- "$fmark"
  done
  spawn_retry_active identify || :
  if [ "$paused" -ne 0 ]; then
    capacity_cause='automatic dispatch is paused'
  elif [ "$resuming" = 1 ]; then
    capacity_cause='waiting for the general-pause resume already in progress'
  elif [ "$capacity_read" -eq 1 ] && [ "$free" -eq 0 ]; then
    [ -n "$capacity_cause" ] || capacity_cause=$(jq -r '.verdict.reasons | join("; ")' <<< "$capacity" 2>/dev/null) || :
    capacity_cause=${capacity_cause:-capacity verdict unavailable}
  fi
  ready_stall_scan "$rows" "$data" "$capacity_cause" "${SPAWN_RETRY_TASK:-$replay_blocker}" "$SPAWN_RETRY_TASK" "$denials" || return 1
  if [ -d "$STATE/owned-waits/dispatch" ]; then owned_wait_pages dispatch || return 1; fi
  # A wake ends this watcher turn, so queue every outcome first and wake once.
  if [ -n "$launched" ]; then
    reason="check: ready work launched automatically with its dispatch rules:$launched"
    fm_wake_append check "autodispatch-${launched# }" "$reason" || return 1
  fi
  for id in $failed; do
    reason="check: automatic launch of ready task $id failed: $(cat "$STATE/.autodispatch-failed-$id" 2>/dev/null); dispatch it manually"
    fm_wake_append check "autodispatch-failed-$id" "$reason" || return 1
  done
  # Recheck native evidence at publication as admission can finish while later
  # rows are examined. A failed attempt loses its lock and is eligible next poll.
  result=
  while IFS= read -r cause; do
    [ -n "$cause" ] || continue
    id=${cause%%:*}
    ready_dispatch_in_progress "$id" && continue
    result="${result:+$result; }$cause"
  done <<< "$left"
  left=$result
  if [ -n "$left" ]; then
    result="check: ready work has free lanes: review and dispatch eligible queued tasks ($left)"
    prior=
    [[ $'\n'"$previous"$'\n' != *$'\n'"$result"$'\n'* ]] || prior=$marker
    # The rows change as briefs arrive; the duty and its clock stay while lanes are free.
    fm_obligation_observe ready-dispatch ready-work free-lanes "$result" "$prior" || return 1
    next=${next:+"$next"$'\n'}$result
    if [[ $'\n'"$previous"$'\n' != *$'\n'"$result"$'\n'* ]]; then
      fm_wake_append check ready-work:primary:dispatch "$result" || return 1
      reason=$result
    fi
  else
    fm_obligation_clear ready-dispatch || return 1
  fi
  if [ "$next" != "$previous" ]; then
    if [ -n "$next" ]; then
      printf '%s\n' "$next" > "$marker" || return 1
    else
      rm -f -- "$marker"
    fi
  fi
  if [ -n "$WATCH_BACKLOG_SIG" ] && watcher_ready_backlog_changed; then
    watcher_write_memo "$STATE/.watch-ready-backlog" "$WATCH_BACKLOG_SIG"
  fi
  [ -z "$reason" ] || fm_obligation_wake "$reason"
}

# Cheap disk probe; the reclaim itself is bin/fm-cleanup.sh --apply, run
# detached at most hourly while disk is low and weekly otherwise, so du never
# stalls supervision. Disk still low after a finished run wakes the primary at
# most every 6 hours. FM_CLEANUP_AUTO=0 restores the old reminder-only probe.
# A low-disk run repeats only once free space has fallen a further
# FM_CLEANUP_LOW_DISK_DROP_KIB since the last run finished, or after
# FM_CLEANUP_LOW_DISK_RECHECK: on 8 Dec the hourly run measured 1,800
# directories to remove 780 KiB, because what fills the disk is not disposable.
cleanup_tick() {
  local now total free floor reason last marker pid log=$STATE/cleanup-last.log settled_at settled_free pressure
  [ -f "${FM_DATA_OVERRIDE:-$FM_HOME/data}/backlog.md" ] ||
    [ -f "$STATE/.watch-worker-completion.stalled" ] || return 0
  now=$(date +%s)
  [ "$(age_of "$STATE/.cleanup-probed")" -ge 60 ] || return 0
  touch "$STATE/.cleanup-probed" || return 1
  # A newer watcher can inherit an older pass whose teardown is still
  # burning CPU. Keep the check off the poll and inventory critical paths.
  if [ -n "${WATCHER_STAGE_OWNER:-}" ] && [ "$STATE" = "$FM_HOME/state" ] &&
    [ -f "$SCRIPT_DIR/fm-cleanup-pressure.py" ] && watcher_stage_owner_current; then
    if pressure=$(python3 -IB "$SCRIPT_DIR/fm-cleanup-pressure.py" recover "$FM_HOME"); then
      if [ -n "$pressure" ]; then
        triage_log "worker cleanup pressure: $pressure"
        reason='worker cleanup used sustained CPU'
        case "$pressure" in
          *'"stopped-close"'*) reason='a stopped teardown was retired under an abandoned completion pass' ;;
        esac
        watch_event_append check cleanup-pressure \
          "check: $reason. Review state/.cleanup-pressure.json before retrying affected closes. Keep the checkout and queue." || return 1
      fi
    else
      triage_log "worker cleanup process observation unavailable"
    fi
  fi
  [ -f "${FM_DATA_OVERRIDE:-$FM_HOME/data}/backlog.md" ] || return 0
  [ -f "$STATE/.cleanup-weekly" ] || printf '%s\n' "$now" > "$STATE/.cleanup-weekly" || return 1
  read -r total free < <(df -Pk "$FM_HOME" 2>/dev/null | awk 'NR==2{print $2, $4}')
  [[ "$total" =~ ^[0-9]+$ && "$free" =~ ^[0-9]+$ ]] || return 0
  # This is the existing bounded probe. No recursive scan or new timer.
  fm_diag_emit disk.sample total_kib="$total" free_kib="$free" 2>/dev/null || :
  floor=$(awk '$1=="min-disk-gb" && $2+0>5 {print $2}' "$CONFIG/lane-capacity" 2>/dev/null)
  reason=$(awk -v t="$total" -v f="$free" -v g="${floor:-5}" 'BEGIN{if(f<t*.15 || f<g*3*1048576) print "low-disk"; else print "weekly"}')
  pid=$(cat "$STATE/.cleanup-run" 2>/dev/null || true)
  if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
    return 0
  fi
  if [ -n "$pid" ]; then
    rm -f -- "$STATE/.cleanup-run"
    printf '%s %s\n' "$now" "$free" > "$STATE/.cleanup-settled" || return 1
    last=$(cat "$STATE/.cleanup-wake" 2>/dev/null || true)
    [[ "$last" =~ ^[0-9]+$ ]] || last=0
    if [ "$reason" = low-disk ] && [ "$((now - last))" -ge 21600 ]; then
      printf '%s\n' "$now" > "$STATE/.cleanup-wake" || return 1
      reason="check: disk still low after automatic cleanup ($(awk '$1=="removed_kib"{print $2}' "$log" 2>/dev/null || true) KiB removed, log $log): $free KiB free of $total; free space now: delete disposable material directly and tell the captain which large consumers remain"
      watch_event_append check disk-low "$reason" || return 1
      fm_obligation_wake "$reason"
      return 0
    fi
  fi
  marker="$STATE/.cleanup-$reason"
  last=$(cat "$marker" 2>/dev/null || true)
  [[ "$last" =~ ^[0-9]+$ ]] || last=0
  [ "$((now - last))" -ge "$([ "$reason" = low-disk ] && echo 3600 || echo 604800)" ] || return 0
  if [ "$reason" = low-disk ] && [ -r "$STATE/.cleanup-settled" ] &&
    read -r settled_at settled_free < "$STATE/.cleanup-settled" &&
    [[ "$settled_at" =~ ^[0-9]+$ && "$settled_free" =~ ^[0-9]+$ ]] &&
    [ "$((now - settled_at))" -lt "${FM_CLEANUP_LOW_DISK_RECHECK:-86400}" ] &&
    [ "$free" -gt "$((settled_free - ${FM_CLEANUP_LOW_DISK_DROP_KIB:-1048576}))" ]; then
    return 0
  fi
  printf '%s\n' "$now" > "$marker" || return 1
  if [ "${FM_CLEANUP_AUTO:-1}" = 0 ]; then
    watch_info_record maintenance "check: disk cleanup ($reason): $free KiB free of $total; run fm-cleanup.sh --apply"
    return 0
  fi
  FM_HOME="$FM_HOME" nohup nice -n 10 bash "$SCRIPT_DIR/fm-cleanup.sh" --apply </dev/null >"$log" 2>&1 &
  printf '%s\n' "$!" > "$STATE/.cleanup-run" || return 1
  watch_info_record maintenance "disk cleanup ($reason) started: $free KiB free of $total"
}

# Retention runs separately from disk cleanup. A slow Treehouse inventory or
# return cannot delay the supervision poll.
worktree_archive_tick() {
  local marker="$STATE/.worktree-archive-tick" meta
  [ "$(age_of "$marker")" -ge 300 ] || return 0
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] || continue
    touch "$marker" || return 1
    (
      FM_ARCHIVE_WATCH_PID="${WATCHER_STAGE_OWNER:-${WATCHER_PID:-}}" \
        FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
        bash "$SCRIPT_DIR/fm-worktree-archive.sh" maintain 2>&1 |
        python3 "$SCRIPT_DIR/fm-redact-log.py" > "$STATE/worktree-archive-last.log"
    ) </dev/null &
    break
  done
}

# A worker result can still need integration. Confirm backlog closure before
# treating a completed worker result as a finished task.
primary_action_task_closed() { # <task>
  local task=$1 last state=0
  fm_watch_backlog_wait_state "$task" obligation || state=$?
  # An authoritative archive entry supersedes runtime residues. The query
  # checks for a current backlog row before it accepts archived history.
  [ "$state" != 6 ] || return 0
  [ "$state" = 0 ] || return 1
  [ ! -f "$STATE/$task.parked" ] || return 1
  if [ -f "$STATE/$task.meta" ]; then
    last=$(status_last_phase_line "$STATE/$task.status")
    [ "$(status_line_verb "$last")" = "done" ] || return 1
  fi
  return 0
}

# Bind the file-backed backlog view to the active adapter configuration and
# both of its files. A non-markdown or unreadable source runs the live probes.
BACKLOG_WAIT_STATE_SIG='' BACKLOG_WAIT_ARCHIVE=''
WATCH_BACKLOG_SIG='' WATCH_BACKLOG_PROBED=0 WATCH_BACKLOG_LIVE=0
watcher_write_memo() { # <path> <value>
  [ ! -L "$1" ] && [ ! -d "$1" ] || return 0
  fm_primary_wake_record "$1" "$2" 2>/dev/null || :
}

watcher_backlog_probe() {
  local data=${FM_DATA_OVERRIDE:-$FM_HOME/data} config_sig prior='' archive='' record="$STATE/.watch-backlog-source"
  local root backend
  WATCH_BACKLOG_PROBED=1
  WATCH_BACKLOG_SIG='' WATCH_BACKLOG_LIVE=0
  config_sig=$(python3 "$SCRIPT_DIR/fm-watch-inputs.py" backlog-config "$data") || return 0
  if [ -f "$record" ] && [ ! -L "$record" ]; then
    { IFS= read -r prior && IFS= read -r archive; } < "$record" || archive=
  fi
  if [ "$prior" != "$config_sig" ] || [ -z "$archive" ]; then
    archive=$(
      # shellcheck source=/dev/null
      . "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
      # shellcheck source=/dev/null
      . "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
      if fm_backlog_markdown_archive_path "$data"; then
        exit 0
      fi
      root=$(fm_backlog_root "$data") || exit 1
      backend=$(fm_tasks_axi_backend "$root") || exit 1
      [ "$backend" != markdown ] || exit 1
      printf 'live\n'
    ) 2>/dev/null || return 0
    watcher_write_memo "$record" "$config_sig"$'\n'"$archive"
  fi
  if [ "$archive" = live ]; then
    WATCH_BACKLOG_LIVE=1
    return 0
  fi
  BACKLOG_WAIT_ARCHIVE=$archive
  WATCH_BACKLOG_SIG=$(python3 "$SCRIPT_DIR/fm-watch-inputs.py" backlog "$data" "$archive" "$config_sig") || WATCH_BACKLOG_SIG=''
}

# The input snapshot precedes all effects. If a producer writes during the
# pass, its next fingerprint differs even if this pass read the old value.
# A receipt is optional evidence, never a source of work or wake ownership.
watcher_scan_inputs() { # <scope> <epoch> [output: watch_scan_rows]
  local source
  case "$1" in
    actions|waits) [ "$WATCH_BACKLOG_PROBED" = 1 ] || watcher_backlog_probe ;;
    signals|turns|wait-signals|heartbeat) [ -z "$WATCH_BACKLOG_SIG" ] || watcher_backlog_wait_load ;;
  esac
  source=$WATCH_BACKLOG_SIG
  [ "$1" != queue-status ] || source=$FM_WAKE_QUEUE
  local rows
  rows=$(python3 "$SCRIPT_DIR/fm-watch-inputs.py" "$1" "$STATE" "$CONFIG" \
    "${FM_DATA_OVERRIDE:-$FM_HOME/data}" "$source" "$2") || rows=''
  WATCH_SCAN_GEN=$((WATCH_SCAN_GEN + 1))
  watch_scan_rows=_fm_scan${WATCH_SCAN_GEN}_
  watcher_index_rows "$1" "$watch_scan_rows" $'\t' "$rows"
}

watcher_scan_lookup() { # <task> [output: scan_sig, scan_prior]
  local name row
  scan_sig='' scan_prior=''
  watcher_index_name name "${watch_scan_rows:-}" "$1" || return 0
  row=${!name-}
  [ -n "$row" ] || return 0
  row=${row#?}
  scan_sig=${row%%$'\t'*}
  [[ "$row" = *$'\t'* ]] && scan_prior=$row
  return 0
}

# Memo tables hold one row per task and are read once per task every round.
# A pattern match over the whole table costs time in proportion to its size on
# every read, which made a few hundred rows cost seconds of CPU per round, so
# each table is split once into one variable per task and read by name.
# Bash 3.2 has no associative arrays; the task id is encoded into the name.
WATCH_SCAN_GEN=0
watcher_index_name() { # <output-var> <prefix> <task>; fails for an unindexable task
  local enc=$3
  [ -n "$2" ] || return 1
  case "$enc" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  enc=${enc//_/_0} enc=${enc//./_1} enc=${enc//-/_2}
  printf -v "$1" '%s' "$2$enc"
}

# Replace the index named by <slot> with <rows>: each line is a task, the
# separator, and its value. The first row for a task wins, as a scan would find
# it; a stored value carries one leading marker so an empty value is present.
watcher_index_rows() { # <slot> <prefix> <separator> <rows>
  local list=_fm_index_names_${1//[!A-Za-z0-9]/_} prefix=$2 sep=$3 line task name names
  names=${!list-}
  # shellcheck disable=SC2086 # a list of validated variable names
  [ -z "$names" ] || unset $names
  names=''
  while IFS= read -r line; do
    case "$line" in *"$sep"*) ;; *) continue ;; esac
    task=${line%%"$sep"*}
    watcher_index_name name "$prefix" "$task" || continue
    [ -z "${!name-}" ] || continue
    printf -v "$name" '+%s' "${line#*"$sep"}"
    names+=" $name"
  done <<< "$4"
  printf -v "$list" '%s' "$names"
}

# An empty deadline requires another observation on the next poll. Zero
# means that only a file can invalidate the result. Positive values expire.
watcher_scan_deadline() { # <epoch or empty> [optional dynamically scoped watch_scan_next]
  [ -n "${watch_scan_next:-}" ] || return 0
  if [ -z "$1" ] || { [ "$1" -gt 0 ] && { [ "$watch_scan_next" = 0 ] || [ "$1" -lt "$watch_scan_next" ]; }; }; then
    watch_scan_next=$1
  fi
}

watcher_scan_record() { # <scope> [input: watch_scan_completed]
  local file="$STATE/.watch-scan-$1" previous=''
  if [ -n "$watch_scan_completed" ]; then
    if [ -f "$file" ] && [ ! -L "$file" ]; then
      { IFS= read -r -d '' previous || :; } 2>/dev/null < "$file"
    fi
    [ "$previous" = "$watch_scan_completed" ] ||
      watcher_write_memo "$file" "${watch_scan_completed%$'\n'}"
  else
    [ ! -e "$file" ] || rm -f -- "$file" 2>/dev/null || :
  fi
}
# A changed backlog used to be asked again one task at a time: one tasks-axi
# show and about fifteen forks of the watcher for each of some fifty tasks, on
# every change (8 Dec: up to a thousand forks and half a minute per pass). One
# listing of every current row, plus the archive's closed rows, answers them
# all with the same codes as the per-task probe below. Anything the listing
# cannot settle (an unreadable row, an id in neither file) is left to
# the per-task read below. A listing whose row count disagrees with its own
# header answers nothing.
fm_watch_backlog_wait_prefill() { # <data-dir> -> task=code lines
  (
    # shellcheck source=/dev/null
    . "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
    # shellcheck source=/dev/null
    . "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
    local abs list archive=''
    abs=$(fm_backlog_data_absolute "$1") || exit 1
    fm_backlog_source_present "$abs" "$1" || exit 1
    list=$(fm_backlog_row_list "$abs" --limit 1000000 --fields held,blocked,hold_kind) || exit 1
    if [ "$BACKLOG_WAIT_ARCHIVE" != - ] && [ -f "$BACKLOG_WAIT_ARCHIVE" ] && [ ! -L "$BACKLOG_WAIT_ARCHIVE" ]; then
      archive=$(fm_backlog_archive_rows "$BACKLOG_WAIT_ARCHIVE" --list) || exit 1
    fi
    printf '%s\n#archive\n%s\n' "$list" "$archive" | LC_ALL=C awk -F, '
      $0 == "#archive" { inarchive = 1; next }
      !inarchive && /^count: [0-9]+$/ { expected = $0; sub(/^count: /, "", expected); next }
      !inarchive && /^  [A-Za-z0-9_][A-Za-z0-9._-]*,/ {
        id = $1; sub(/^ +/, "", id); rows++
        hk = $NF; gsub(/"/, "", hk); blocked = $(NF - 1); held = $(NF - 2)
        if ($2 == "done") code = 0
        else if ($2 == "queued" || $2 == "in_flight") {
          if (blocked == "yes" || (held == "yes" && hk == "future")) code = 5
          else code = hk ~ /^(captain|parked|external)$/ ? 4 : 1
        }
        else { seen[id] = 1; next }
        seen[id] = 1; print id "=" code; next
      }
      inarchive && /^- \[x\] [A-Za-z0-9_][A-Za-z0-9._-]*([[:space:]]|$)/ {
        id = substr($0, 7); sub(/[[:space:]].*/, "", id)
        if (!(id in seen)) { seen[id] = 1; print id "=6" }
      }
      inarchive && /^- \[.\] / { id = substr($0, 7); sub(/[[:space:]].*/, "", id); seen[id] = 1 }
      END { if (expected == "" || rows != expected + 0) exit 1 }
    '
  ) 2>/dev/null
}

watcher_backlog_wait_load() {
  local data=${FM_DATA_OVERRIDE:-$FM_HOME/data} sig head body='' store="$STATE/.backlog-wait-state"
  [ "$WATCH_BACKLOG_PROBED" = 1 ] || watcher_backlog_probe
  sig=$WATCH_BACKLOG_SIG
  if [ -z "$sig" ]; then
    [ -z "$BACKLOG_WAIT_STATE_SIG" ] || watcher_index_rows backlog-wait _fm_bwait_ = ''
    BACKLOG_WAIT_STATE_SIG=''
  elif [ "$sig" != "$BACKLOG_WAIT_STATE_SIG" ]; then
    BACKLOG_WAIT_STATE_SIG=$sig
    if [ -f "$store" ] && [ ! -L "$store" ] &&
      { IFS= read -r head && { IFS= read -r -d '' body || :; }; } < "$store" 2>/dev/null &&
      [ "$head" = "$sig" ]; then
      :
    elif [ "${FM_BACKLOG_WAIT_PREFILL:-1}" != 0 ] && body=$(fm_watch_backlog_wait_prefill "$data"); then
      watcher_write_memo "$store" "$sig"$'\n'"$body"
    else
      body=''
    fi
    watcher_index_rows backlog-wait _fm_bwait_ = "$body"
  fi
}

fm_watch_backlog_wait_state() { # <task> [obligation: 4 hold, 5 checkable prerequisite, 6 archived]
  local task=$1 data=${FM_DATA_OVERRIDE:-$FM_HOME/data} sig rc name
  watcher_backlog_wait_load
  sig=$WATCH_BACKLOG_SIG
  if [ -n "$BACKLOG_WAIT_STATE_SIG" ] && watcher_index_name name _fm_bwait_ "$task"; then
    rc=${!name-}
    case "$rc" in
      +[0-9])
        rc=${rc#+}
        case "$rc:${2:-}" in *:obligation) ;; 4:*|5:*) rc=1 ;; 6:*) rc=0 ;; esac
        return "$rc" ;;
    esac
  fi
  rc=0
  (
    # shellcheck source=/dev/null
    . "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
    # shellcheck source=/dev/null
    . "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
    local observed=0
    fm_backlog_task_wait_state "$data" "$task" archive-distinct || observed=$?
    if [ "$observed" = 1 ]; then
      fm_backlog_open_prerequisite_code || exit "$?"
    fi
    exit "$observed"
  ) >/dev/null 2>&1 || rc=$?
  # Keep individual fallbacks local. Another watcher child can publish the
  # complete view while this read runs, and a partial view must not replace it.
  if [ -n "$sig" ] && [ "$rc" != 2 ] && [ "$rc" -le 6 ] && [ "$sig" = "$BACKLOG_WAIT_STATE_SIG" ] &&
    watcher_index_name name _fm_bwait_ "$task" && [ -z "${!name-}" ]; then
    printf -v "$name" '+%s' "$rc"
    _fm_index_names_backlog_wait+=" $name"
  fi
  case "$rc:${2:-}" in *:obligation) ;; 4:*|5:*) rc=1 ;; 6:*) rc=0 ;; esac
  return "$rc"
}

watch_obligation_task_waiting() { # <task> <obligation-id>
  local state=0 parked=0
  fm_watch_backlog_wait_state "$1" obligation || state=$?
  if [ "$state" = 4 ] || [ "$state" = 5 ]; then
    # A parked snapshot covers its original status. A later status can
    # create an independent obligation while the board is still parked.
    case "$2" in status-*) status_parked_unchanged "$1" || parked=$? ;; esac
    [ "$parked" != 2 ]
  else
    [ "$state" = 2 ] && fm_wake_obligation_deferred "$2"
  fi
}

# Every overdue primary action used to queue its own reminder, so a primary
# that fell behind received one more row per open action each period, spent
# its context reading them, relayed sooner and fell further behind. Due
# reminders are posted as one digest row: the count, the oldest few, and the
# command that lists them all. Each new action still wakes on its own once.
primary_action_digest() {  # <rows: minutes TAB reason, one per line>
  local rows count oldest line list='' shown=0 message published
  rows=$(printf '%s' "$1" | sort -t "$(printf '\t')" -k1,1nr)
  count=$(printf '%s\n' "$rows" | grep -c .)
  oldest=${rows%%$'\t'*}
  if [ "$count" -eq 1 ]; then
    message="check: still unattended for $oldest min: ${rows#*$'\t'}. Settle it with verified evidence or assign its key through bin/fm-primary-action.sh reconcile."
  else
    while IFS= read -r line; do
      [ "$shown" -lt 5 ] || break
      line=${line#*$'\t'}; line=${line#action for the primary: }
      [ "${#line}" -le 200 ] || line="${line:0:200}..."
      list="${list:+$list; }$line"
      shown=$((shown + 1))
    done <<< "$rows"
    [ "$count" -le "$shown" ] || list="$list; and $((count - shown)) more"
    message="check: still unattended for $oldest min: $count actions for the primary, oldest first: $list. Use bin/fm-primary-action.sh pending, then settle all verified results or assign the remaining keys in one reconcile batch."
  fi
  # Rows from the per-action reminders this digest replaced are superseded.
  fm_wake_queue_prune_checks "$STATE" obligation:action- || return 1
  published=$(primary_action_digest_publish "$count" "$message") || return 1
  primary_action_digest_commit || return 1
  [ -z "$published" ] || fm_obligation_wake "$published"
}

primary_action_digest_publish() (  # <count> <message>, print the published reason
  local count=$1 message=$2 path="$STATE/.obligation-primary-actions" saved tmp
  fm_lock_acquire_wait_max "$FM_WAKE_QUEUE_LOCK" 5 || return 1
  trap 'fm_lock_release "$FM_WAKE_QUEUE_LOCK"' EXIT
  # The drain also records the receipt if the watcher stops after the append.
  if [ -f "$path.pending" ] && IFS= read -r saved < "$path.pending" &&
    fm_wake_queued_carries_locked check obligation:primary-actions "$saved"; then
    fm_wake_commit_action_digest_locked "$saved" || return 1
  fi
  # Apply the recovered receipt before publishing another digest. It carries
  # deadline updates for the exact actions covered by the recovered row.
  [ ! -f "$path.received" ] || return 0
  tmp=$(mktemp "$STATE/.action-digest.XXXXXX") || return 1
  if ! { printf '%s\n' "$message" "${obligation_due[@]}" > "$tmp" && _fm_atomic_replace "$tmp" "$path.pending"; }; then
    rm -f -- "$tmp"
    return 1
  fi
  printf '%s\n' "$count" > "$path" || return 1
  fm_wake_append_locked check obligation:primary-actions "$message" || return 1
  fm_wake_commit_action_digest_locked "$message" || return 1
  printf '%s\n' "$message"
)

primary_action_digest_commit() {
  local receipt="$STATE/.obligation-primary-actions.received" key first last now id deadline file opened prior identity
  [ -f "$receipt" ] || return 0
  {
    IFS= read -r || return 1
    while IFS=$'\t' read -r key first last now id deadline; do
      file="$STATE/.obligation-$key"
      [ -f "$file" ] || continue
      { IFS= read -r opened; IFS= read -r prior; IFS= read -r identity; } < "$file" || continue
      [ "$opened:$prior:$identity" = "$first:$last:$id" ] || continue
      fm_obligation_write "$file" "$first" "$now" "$id" "$deadline" || return 1
      _fm_obligation_overdue_event primary-action "$key" "$first" "$last" "$now"
    done
  } < "$receipt"
  rm -f -- "$receipt"
}

# Open actions remain actionable after closure; only unobserved legacy archive
# entries retain the old automatic cleanup behavior.
primary_action_task_tick() { # <action-dir> <task>
  local dir=$1 task=$2 file key id marker reason description='' opened deadline
  local closed task_closed='' backlog_rc obligation_next_at='' archive_state
  for file in "$dir"/*; do
    [ -f "$file" ] && [ ! -L "$file" ] && [ ! -L "${file%/*}" ] || continue
    watcher_poll_progress
    key=${file##*/}
    case "$task:$key" in *[!A-Za-z0-9._:-]*|:*|*:) continue ;; esac
    closed=1
    if [ -z "$task_closed" ]; then
      task_closed=1
      if primary_action_task_closed "$task"; then
        task_closed=0
      else
        backlog_rc=0
        fm_watch_backlog_wait_state "$task" || backlog_rc=$?
        case "$backlog_rc" in
          2) watcher_scan_deadline '' ;;
          3) task_closed=3 ;;
        esac
      fi
    fi
    closed=$task_closed
    # A completed task cannot still need dispatch to start it. These actions
    # are generated by the dispatch-wait producer and become obsolete here.
    if [ "$closed" = 0 ] && fm_dispatch_wait_action_key "$key"; then
      FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-primary-action.sh" \
        resolve "$task" "$key" --evidence "Task closed; dispatch is no longer needed: $task" >/dev/null || return 1
      continue
    fi
    archive_state=0
    fm_watch_backlog_wait_state "$task" obligation || archive_state=$?
    if [ "$archive_state" = 6 ] && [ ! -f "$dir/.live-$key" ] &&
      [[ ! "$key" =~ ^admitted-[0-9]+-[0-9]+$ ]]; then
      FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-primary-action.sh" \
        resolve "$task" "$key" --evidence "Verified closed in the task backlog or archive: $task" >/dev/null || return 1
      continue
    fi
    # Record legacy actions while their owner is still visible. This survives
    # later archival and applies equally to actions written before an upgrade.
    [ -f "$dir/.live-$key" ] || : > "$dir/.live-$key" || return 1
    if [ "$closed" = 0 ] && [ ! -f "$dir/.closure-notice-$key" ]; then
      if fm_primary_action_description "$file" description; then
        fm_wake_append check "primary-action:$task:$key" \
          "check: action for the primary: $task ($key): $description" || return 1
        : > "$dir/.closure-notice-$key" || return 1
      fi
    fi
    # A dispatch wait owns a single checked notice for its recorded cause.
    fm_dispatch_wait_action_key "$key" && continue
    id="action-${#task}-$task-$key"
    marker="$STATE/.obligation-$id"
    if [ "$closed" = 3 ]; then
      if [ ! -f "$dir/.orphan-$key" ]; then
        FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-primary-action.sh" orphan "$task" "$key" || return 1
        obligation_batch_reason="check: orphaned primary actions need adoption or retirement"
      fi
      continue
    fi
    [ ! -e "$dir/.orphan-$key" ] || rm -f -- "$dir/.orphan-$key"
    if fm_primary_action_held "$task"; then
      fm_obligation_defer "$id" || return 1
      continue
    fi
    # Recover a checked producer that stopped before publishing the wake.
    if [ -f "$dir/.check-pending-$key" ]; then
      watcher_scan_deadline ''
      FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" fm_run_timed 10 "$SCRIPT_DIR/fm-primary-action.sh" \
        open "$task" "$key" "$(cat "$dir/.check-pending-$key")" --require-check ||
        triage_log "primary action check publication deferred: $task/$key"
    fi
    if ! fm_primary_action_description "$file" description; then
      [ -f "$file" ] || continue
      description='description unavailable'
    fi
    reason="action for the primary: $task ($key): $description"
    if [ ! -f "$marker" ] && [ ! -f "$dir/.check-published-$key" ] && [ ! -f "$dir/.check-pending-$key" ]; then
      if [ "$pending_loaded" -eq 0 ]; then
        pending=$(fm_wake_queued_keys check) || return 1
        pending_loaded=1
      fi
      if [[ $'\n'"$pending"$'\n' != *$'\n'"primary-action:$task:$key"$'\n'* ]]; then
        fm_wake_append check "primary-action:$task:$key" "check: $reason" || return 1
        obligation_batch_reason="check: $reason"
      fi
    fi
    task_open=$((task_open + 1))
    fm_obligation_observe "$id" primary-action "$task:$key" "$reason" "$file" "$task" '' \
      "$((obligation_interval > 3600 ? 3600 : obligation_interval))" || return 1
    watcher_scan_deadline "$obligation_next_at"
    if [ -n "$obligation_now" ] && [ -f "$marker" ] &&
      { IFS= read -r opened && IFS= read -r _ && IFS= read -r _ && IFS= read -r deadline; } < "$marker" &&
      [[ "$opened:$deadline" =~ ^[0-9]{1,12}:[0-9]{1,12}$ ]] &&
      [ "$obligation_now" -ge "$deadline" ]; then
      task_overdue=$((task_overdue + 1))
      if [ "$task_overdue" -eq 1 ] || [ "$opened" -lt "$task_oldest" ]; then
        task_oldest=$opened
      fi
      if [ "$((obligation_now - opened))" -le 7200 ]; then
        watcher_scan_deadline "$((opened + 7201))"
      fi
    fi
  done
}

# A task's cached counts still participate in the fleet-wide digest alarm.
primary_action_tick() {
  local dir task pending='' old rest length old_task old_key pending_loaded=0
  local obligation_collect='' open_actions=0 obligation_now obligation_interval
  local overdue=0 oldest=0 alarm="$STATE/.primary-action-code-red"
  local -a obligation_due=()
  local fm_task_notice_paused_seen=' ' primary_action_hold_already_checked=1
  local _FM_OBLIGATION_CAP=''
  local watch_scan_rows watch_scan_completed='' watch_scan_next scan_sig scan_prior checked
  local task_open task_overdue task_oldest
  [ -d "$STATE/primary-actions" ] || { rm -f -- "$STATE/.obligation-primary-actions" "$alarm"; return 0; }
  obligation_now=$(fm_platform_epoch) || return 1
  obligation_interval=$(fm_obligation_interval) || return 1
  primary_action_digest_commit || return 1
  watcher_backlog_wait_load
  watcher_scan_inputs actions "$obligation_now"
  for dir in "$STATE"/primary-actions/*; do
    [ -d "$dir" ] && [ ! -L "$dir" ] || continue
    task=${dir##*/}
    case "$task" in *[!A-Za-z0-9._-]*) continue ;; esac
    watcher_scan_lookup "$task"
    if [ -n "$scan_prior" ]; then
      IFS=$'\t' read -r scan_sig checked watch_scan_next task_open task_overdue task_oldest <<< "$scan_prior"
    else
      checked=$obligation_now watch_scan_next=0 task_open=0 task_overdue=0 task_oldest=0
      primary_action_task_tick "$dir" "$task" || return 1
    fi
    open_actions=$((open_actions + task_open))
    overdue=$((overdue + task_overdue))
    if [ "$task_overdue" -gt 0 ] && [ "$((obligation_now - task_oldest))" -gt "$oldest" ]; then
      oldest=$((obligation_now - task_oldest))
    fi
    if [ -n "$scan_sig" ] && [ -n "$watch_scan_next" ]; then
      watch_scan_completed+="$task"$'\t'"$scan_sig"$'\t'"$checked"$'\t'"$watch_scan_next"$'\t'"$task_open"$'\t'"$task_overdue"$'\t'"$task_oldest"$'\n'
    fi
  done
  if [ -n "$obligation_collect" ]; then
    primary_action_digest "$obligation_collect" || return 1
  elif [ "$open_actions" -eq 0 ]; then
    rm -f -- "$STATE/.obligation-primary-actions" "$STATE/.obligation-primary-actions.pending"
  fi
  if [ "$overdue" -gt 10 ] || [ "$oldest" -gt 7200 ]; then
    if [ ! -f "$alarm" ]; then
      local alarm_reason="check: FIRSTMATE FAULT (code red): $overdue overdue primary actions, oldest $((oldest / 60)) min. Settle or assign the batch before ordinary work."
      fm_wake_append check firstmate-fault:primary-action-queue "$alarm_reason" || return 1
      : > "$alarm" || return 1
      fm_obligation_wake "$alarm_reason"
    fi
  else
    [ ! -e "$alarm" ] || rm -f -- "$alarm"
  fi
  for old in "$STATE"/.obligation-action-*; do
    [ -f "$old" ] || continue
    rest=${old##*/.obligation-action-}; length=${rest%%-*}; rest=${rest#*-}
    case "$length" in ''|*[!0-9]*) continue ;; esac
    old_task=${rest:0:length}; old_key=${rest:length+1}
    [ -f "$STATE/primary-actions/$old_task/$old_key" ] || fm_obligation_clear "action-$length-$old_task-$old_key" || return 1
  done
  watcher_scan_record actions
}

task_waits_tick() {
  local meta task orphan w declared_wait wait_scan_now wait_recheck_at
  local wait_paced=0 wait_cursor='' setting='' resume_lock="$STATE/.watch-general-resume.lock"
  local -a wait_selected=()
  if [ "${FM_USAGE_PROFILE:-}" != off ] && [ -f "$CONFIG/desktop-reserve" ] && [ ! -L "$CONFIG/desktop-reserve" ]; then
    fm_lock_read_value setting "$CONFIG/desktop-reserve"
    case "$setting" in
      one|half)
        wait_paced=1
        fm_lock_read_value wait_cursor "$STATE/.watch-timed-resume.cursor"
        ;;
    esac
  fi
  local verified_job_waits=''
  local watch_scan_rows watch_scan_completed='' scan_sig scan_prior
  fm_epoch_seconds_to wait_scan_now
  watcher_scan_inputs waits "$wait_scan_now"
  for meta in "$STATE"/*.meta "$STATE"/*.parked; do
    [ -f "$meta" ] || continue
    watcher_poll_progress
    task=${meta##*/}
    orphan=0
    case "$task" in
      *.parked) task=${task%.parked}; [ ! -f "$STATE/$task.meta" ] || continue; orphan=1 ;;
      *) task=${task%.meta} ;;
    esac
    watcher_scan_lookup "$task"
    if [ -n "$scan_prior" ]; then
      watch_scan_completed+="$task"$'\t'"$scan_prior"$'\n'
      continue
    fi
    task_lifecycle_busy "$task" && continue
    wait_recheck_at=''
    if [ "$orphan" = 1 ]; then
      parked_orphan_tick "$task" || return 1
    else
      w=''
      if [ -f "$STATE/$task.parked" ]; then
        fm_meta_get "$STATE/$task.parked" window w
      else
        fm_backend_target_of_meta "$meta" w || :
      fi
      status_parked_wait_line "$STATE/$task.status" declared_wait
      paused_until_resume "$w" "$task" "$declared_wait" || return 1
    fi
    if [ -n "$scan_sig" ] && [ -n "$wait_recheck_at" ]; then
      watch_scan_completed+="$task"$'\t'"$scan_sig"$'\t'"$wait_scan_now"$'\t'"$wait_recheck_at"$'\t0\t0\t0\n'
    fi
  done
  watcher_scan_record waits || return 1
  if [ -n "${wait_selected[0]:-}" ] && ! pause_operation_running "$resume_lock"; then
    pause_operation_start "${wait_selected[0]}" "$resume_lock" pause_timed_delivery "${wait_selected[@]:1}"
  fi
}

# Collect rows from each due scan before wake() exits this watcher turn.
ready_obligations_tick() {
  local obligation_batch_reason='' pause_general_dispatched=0
  # Stamped at the start, as the pane pass is: a pass a wake ends still counts.
  touch "$STATE/.ready-observed"
  watcher_phase_part resume-parked
  pause_resume_tick || return 1
  watcher_phase_part ready-work
  ready_work_tick "$@" || return 1
  [ -z "$obligation_batch_reason" ] || wake "$obligation_batch_reason"
}

# Notes and decision resolutions can follow completion without reopening work.
watch_task_finished() {  # <task>
  local last
  [ -n "$1" ] || return 1
  last=$(status_last_phase_line "$STATE/$1.status")
  case "$(status_line_verb "$last")" in done|failed) return 0 ;; esac
  return 1
}

# Control and spawn own their per-task lifecycle locks. A live owner is changing
# the endpoint deliberately, so its transient absence is not recovery evidence.
task_lifecycle_busy() {  # <task>
  local lock owner
  for lock in "$STATE/.control-$1.lock" "$STATE/.spawn-$1.lock"; do
    [ -f "$lock/pid" ] || continue
    owner=
    IFS= read -r owner 2>/dev/null < "$lock/pid" || [ -n "$owner" ] || continue
    fm_pid_alive "$owner" && return 0
  done
  return 1
}

# Re-read decision state at delivery, not just at publication. A queue row is
# notification history: a later answer can make it informational before we run.
# Terminal results and unknown/unreadable events keep their immediate delivery.
watch_queued_decision_actionable() {  # <task>
  local task=$1 file="$STATE/$1.status" open last rc=0
  [ -f "$file" ] && [ -r "$file" ] && [ ! -L "$file" ] || return 0
  # Memoize only verified negative decisions. Every live question is
  # evaluated in its original position with its original actor/hold checks.
  if [ "${watch_queue_probe:-0}" = 1 ]; then
    if [ -z "$watch_queue_now" ]; then
      fm_epoch_seconds_to watch_queue_now
      watcher_scan_inputs queue-status "$watch_queue_now"
    fi
    watcher_scan_lookup "$task"
    if [ -n "$scan_prior" ]; then
      watch_scan_completed+="$task"$'\t'"$scan_prior"$'\n'
      return 1
    fi
  fi
  status_open_decisions_incremental "$file" '' verified open || rc=$?
  { [ "$rc" -eq 0 ] || [ "$rc" -eq 2 ]; } && [ -z "$open" ] || return 0
  _fm_status_latest_line_into '' "$file" last
  status_is_captain_held "$last" && return 0
  status_is_captain_relevant "$last" && return 0
  if [ "${watch_queue_probe:-0}" = 1 ] && [ "$rc" -eq 0 ] &&
    [ -n "$last" ] && [ -n "$scan_sig" ]; then
    watch_scan_completed+="$task"$'\t'"$scan_sig"$'\t'"$watch_queue_now"$'\t0\t0\t0\t0\n'
  fi
  return 1
}

watch_queued_event_actionable() {  # <kind> <key> <payload> [epoch sequence]
  local kind=$1 key=$2 payload=$3 task pending alive meta rest wedge=0
  fm_wake_notice_presentable "$kind" "$key" "$payload" '' "${4:-}" "${5:-}" || return 1
  [ "$FM_WAKE_ROW_STATE" != companion ] || return 1
  case "$payload" in
    "stale: $key (idle "*"s, possible wedge, escalation "*) wedge=1 ;;
  esac
  case "$kind" in
    check)
      # The queue can lead the check's receipt or registration retirement.
      # While that transaction finishes, unrelated rows remain eligible.
      if [ -z "${WATCHER_STAGE_NAME:-}" ] &&
        { IFS= read -r pending < "$STATE/.watch-check-publishing"; } 2>/dev/null &&
        [ "$pending" = "$key" ] && pause_operation_running "$STATE/.watch-stage-checks.lock"; then
        return 1
      fi
      case "$key" in
        secondmate-relaunch-*|secondmate-reachable-*|secondmate-wake-loop-*)
          if [ -z "${WATCHER_STAGE_NAME:-}" ] && secondmate_publishing_now; then return 1; fi ;;
        informational-summary) ! codex_primary_owner; return ;;
        worker-idle:*)
          task=${key#worker-idle:}
          [[ $task =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || return 0
          if [ -s "$STATE/.idle-reviewed-$task" ] && codex_primary_owner &&
            ! compgen -G "$STATE/$task.inbox/*.msg" >/dev/null &&
            rest=$(python3 "$SCRIPT_DIR/fm-worker-message.py" idle-revision "$STATE" "$task") &&
            [ "$rest" = "$(cat "$STATE/.idle-reviewed-$task")" ]; then return 1; fi
          return 0 ;;
        idle-review:*)
          task=${key#idle-review:}
          [[ $task =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || return 1
          watch_task_finished "$task" && return 1
          # A newer revision supersedes the old notice. Missing evidence keeps
          # the queued review eligible for recovery.
          rest=$(python3 "$SCRIPT_DIR/fm-worker-message.py" idle-revision "$STATE" "$task") || return 0
          [[ $payload == *" revision=$rest" ]]; return ;;
        # Shared queue eligibility has already rechecked the exact attempt.
        test-run-stall:*|worker-error:*) return 0 ;;
        procevent:*) procevent_queue_key_due "$key"; return ;;
        worker-message:*) return 0 ;;
      esac
      # Ordinary endpoint timers are observations. A confirmed live wedge is
      # handled below once its threshold has enriched the wake with evidence.
      meta=$(fm_backend_meta_for_window "$key" "$STATE") || return 0
      [ -n "$meta" ] || return 0
      task=${meta##*/}; task=${task%.meta}
      ;;
    heartbeat)
      [ "${FM_HEARTBEAT_ACTIONABLE:-0}" = 1 ] || heartbeat_scan_finds_actionable
      return ;;
    signal)
      case "$key" in *.turn-ended) return 1 ;; esac
      case "$key:$payload" in *.status:needs-decision:*) ;; *) return 0 ;; esac
      # A rejected status transition is an immutable error, not a question
      # that a later answer can retire. Only the span classifier emits this type.
      case "$payload" in 'needs-decision: status-error: '*) return 0 ;; esac
      watch_queued_decision_actionable "${key%.status}"
      return
      ;;
    stale)
      case "$key" in
        inbox-ack:*)
          task=${key#inbox-ack:}; task=${task%:*}
          case "$task" in ''|*[!a-zA-Z0-9_.-]*) return 1 ;; esac
          fm_task_inbox_seq_of "${key##*:}" >/dev/null && [ -f "$STATE/$task.inbox/${key##*:}" ]
          return ;;
      esac
      task=$(window_to_task "$key" "$STATE"); [ -n "$task" ] || return 0 ;;
    *) return 0 ;;
  esac
  if [ "$wedge" -eq 1 ] && watch_task_finished "$task"; then
    return 1
  fi
  pending=$(find "$STATE/$task.inbox" -maxdepth 1 -name '*.msg' -print -quit 2>/dev/null)
  [ -z "$pending" ] || return 0
  alive=$(fm_backend_agent_state "$(window_backend "$key")" "$key" 2>/dev/null) || alive=unknown
  case "$alive" in
    dead|missing) return 0 ;;
    alive)
      [ "$wedge" -eq 0 ] || return 0
      if [ "$kind" = stale ] && [ "$payload" = "stale: $key" ]; then
        meta="$STATE/$task.meta"
        case "$(fm_busy_classify_meta "$meta" "$task" "$STATE")" in busy\ *) return 1 ;; esac
        return 0
      fi ;;
    *)
      [ "$wedge" -eq 0 ] || return 0
      [ "$kind" != stale ] || [ "$payload" != "stale: $key" ] || return 0 ;;
  esac
  # Ordinary live observations have their own authoritative events.
  return 1
}

main_has_eligible_queued_row() {  # [status | check | first | latest [maximum row] | exact <row>]
  # shellcheck disable=SC2034 # The shared wake predicate consumes this pass's samples.
  local fm_wake_idle_samples='' fm_wake_idle_deadline='' fm_notice_scope='' fm_notice_budget_scope=''
  local epoch seq kind key payload row pick=${1:-} limit=${2:-} grant=''
  local watch_queue_probe=1 watch_queue_now='' watch_scan_rows watch_scan_completed='' scan_sig scan_prior
  fm_wake_quota_mode main
  FM_PRIMARY_WAKE_ROW=
  FM_PRIMARY_WAKE_PROCESS_EVENT=0
  FM_WAKE_CLOCK_OBSERVATIONS=
  FM_WAKE_HELD_STALE_ROWS=''
  [ -f "$FM_WAKE_QUEUE" ] || return 1
  [ -r "$FM_WAKE_QUEUE" ] || { [ -z "$pick" ]; return; }
  # The row predicate already checks holds. Counting first revisits unrelated
  # rows even when the caller only needs the first eligible status or check.
  if fm_wake_branch_grant_live "$STATE/.branch-eligible-rows" "$STATE/.branch-eligible-owner"; then
    grant="$STATE/.branch-eligible-rows"
  fi
  while IFS=$'\t' read -r epoch seq kind key payload; do
    [ -n "$seq" ] || continue
    fm_wake_quota_row_allowed "$FM_WAKE_QUOTA_MODE" "$kind" "$key" || continue
    case "$pick" in
      status) [ "$kind" = signal ] && [[ "$key" = *.status ]] || continue ;;
      check) [ "$kind" = check ] || continue ;;
    esac
    row="$epoch-$seq"
    case "$pick" in
      exact) [ "$row" = "$limit" ] || continue ;;
      *) if [ -n "$limit" ]; then fm_primary_wake_row_covered "$row" "$limit" || continue; fi ;;
    esac
    FM_WAKE_ROW_STATE=''
    if ! watch_queued_event_actionable "$kind" "$key" "$payload" "$epoch" "$seq"; then
      if [ "$FM_WAKE_ROW_STATE" = held ]; then
        FM_WAKE_CLOCK_OBSERVATIONS+="$row held"$'\n'
        [ "$kind" != stale ] || FM_WAKE_HELD_STALE_ROWS+="$row "
      fi
      continue
    fi
    if [ "$FM_WAKE_ROW_STATE" = due ]; then
      FM_WAKE_CLOCK_OBSERVATIONS+="$row due"$'\n'
    fi
    FM_PRIMARY_WAKE_ROW=$row
    case "$kind:$key" in check:procevent:*) FM_PRIMARY_WAKE_PROCESS_EVENT=1 ;; *) FM_PRIMARY_WAKE_PROCESS_EVENT=0 ;; esac
    case "$pick" in latest) ;; *) break ;; esac
  done < <(_fm_wake_filter_pending_rows main "$grant" '' < "$FM_WAKE_QUEUE")
  [ -z "$watch_queue_now" ] || watcher_scan_record queue-status
  [ -n "$FM_PRIMARY_WAKE_ROW" ]
}

# Capture only main-owned status rows represented by this delivery. Commit their
# heartbeat position after output succeeds; a later append remains unread.
queued_status_surface_snapshot() {
  local epoch seq kind key payload file endpoint ident meta window meta_index
  [ -r "$FM_WAKE_QUEUE" ] || return 0
  fm_backend_meta_window_index "$STATE" meta_index
  while IFS=$'\t' read -r epoch seq kind key payload; do
    if fm_wake_branch_grant_live "$STATE/.branch-eligible-rows" "$STATE/.branch-eligible-owner" \
      && grep -Fxq "$seq" "$STATE/.branch-eligible-rows"; then continue; fi
    if [ "$kind" = heartbeat ]; then
      heartbeat_scan_finds_actionable || true
      printf '%s' "$FM_HEARTBEAT_SURFACE_ENDPOINTS"
      continue
    fi
    case "$kind" in
      signal)
        fm_wake_status_key_map "$key" || continue
        file="$STATE/$FM_WAKE_STATUS_KEY"
        ;;
      stale|check)
        window=${key#native-transition:}
        fm_backend_meta_from_index "$meta_index" "$window" meta || continue
        [ -n "$meta" ] || continue
        file="${meta%.meta}.status"
        ;;
      *) continue ;;
    esac
    watch_queued_event_actionable "$kind" "$key" "$payload" "$epoch" "$seq" || continue
    [ -f "$file" ] && [ -r "$file" ] && [ ! -L "$file" ] || continue
    ident=$(_fm_open_decisions_file_ident "$file") || continue
    endpoint=$(_fm_status_file_size "$file") || continue
    [ "$ident" = "$(_fm_open_decisions_file_ident "$file")" ] || continue
    printf '%s\t%s\t%s\n' "$file" "$endpoint" "$ident"
  done < "$FM_WAKE_QUEUE"
}

WATCHER_PROGRESS_AT=-5
WATCHER_PHASE='' WATCHER_PHASE_STARTED=0 WATCHER_COMPLETE_POLLS=0

# A replaced watcher stands down without touching the survivor's lock.
watcher_require_owner() {
  local owner
  watcher_require_home
  IFS= read -r owner < "$WATCH_LOCK/pid" || exit 1
  [ "$owner" = "$WATCHER_PID" ] || exit 0
}

# Only the singleton's completed work units advance the liveness beacon.
watcher_poll_progress() {
  [ -n "${WATCHER_PID:-}" ] || return 0
  [ "$((SECONDS - WATCHER_PROGRESS_AT))" -ge 5 ] || return 0
  WATCHER_PROGRESS_AT=$SECONDS
  watcher_require_owner
  touch "$BEAT"
  # Start completion and inspect declared waits before offering a wake. The
  # worker-signals phase owns the initial offer and services a ready check
  # before a status row in the same batch can end the cycle.
  case "$WATCHER_PHASE" in
    worker-completion|declared-waits|worker-signals) ;;
    *) watcher_surface_priority_queue status ;;
  esac
}

# Once the previous check has left the queue, give ready work a turn before
# the next check ends this watcher. The ordinary drain still owns both rows.
watcher_ready_after_check() {
  local prior='' row marker="$STATE/.ready-work-after-check" present=0
  main_has_eligible_queued_row check || return 0
  row=$FM_PRIMARY_WAKE_ROW
  [ ! -L "$marker" ] || return 1
  if [ -f "$marker" ]; then
    IFS= read -r prior < "$marker" || return 1
    fm_primary_wake_row_valid "$prior" || return 1
    [ "$prior" != "$row" ] || return 0
    awk -F '\t' -v prior="$prior" '$1 "-" $2 == prior {found=1; exit} END {exit !found}' "$FM_WAKE_QUEUE" || present=$?
    case "$present" in
      0) ;;
      1)
        watcher_stage_start ready ready_obligations_tick rearm
        [ "$WATCHER_STAGE_STARTED_NOW" = 1 ] || return 0
        ;;
      *) return 1 ;;
    esac
  fi
  fm_primary_wake_record "$marker" "$row"
}

# Status publishers commit their classified span after queueing. Keep its
# existing actor/urgency gate usable between units of the ordinary poll.
watcher_surface_priority_queue() {
  local mode=${1:-all} found
  [ -s "$FM_WAKE_QUEUE" ] || return 0
  found=$(awk -v mode="$mode" -F '\t' '
      $3 == "signal" && $4 ~ /\.status$/ { status=1; exit }
      mode == "all" && $3 == "check" { check=1 }
      END { if (status) print "status"; else if (check) print "check" }' "$FM_WAKE_QUEUE")
  if [ -n "$found" ]; then
    [ "$mode" != status ] || main_has_eligible_queued_row status || return 0
    if [ "$mode" = all ]; then
      watcher_ready_after_check || triage_log "ready work could not be checked between queue reminders"
    fi
    resurface_after_downtime
  fi
}

watcher_record_phase() {
  local elapsed=$((SECONDS - WATCHER_PHASE_STARTED))
  [ -n "$WATCHER_PHASE" ] && [ "$elapsed" -ge 5 ] || return 0
  fm_diag_emit operation.stage operation=watcher-poll stage="$WATCHER_PHASE" \
    run="$WATCHER_PID" ms="$((elapsed * 1000))" rc="$1"
}

# Name the slow part of a phase: a part that takes a second or more is
# recorded as a stage of an operation named after the phase. Quick parts are
# not recorded, so an idle poll adds nothing to the diagnostic log.
WATCHER_PART='' WATCHER_PART_START=0
watcher_phase_part() {  # <next part>|''
  local now
  fm_diag_now_ms
  now=$FM_DIAG_MS
  if [ -n "$WATCHER_PART" ] && [ "$((now - WATCHER_PART_START))" -ge 1000 ]; then
    fm_diag_emit operation.stage operation="${WATCHER_PHASE:-watcher}" stage="$WATCHER_PART" \
      run="${WATCHER_PID:-$$}" ms="$((now - WATCHER_PART_START))" rc=0
  fi
  WATCHER_PART=$1 WATCHER_PART_START=$now
}

watcher_poll_phase() {
  [ -n "${WATCHER_PID:-}" ] || return 0
  watcher_record_phase 0
  WATCHER_PHASE=$1 WATCHER_PHASE_STARTED=$SECONDS
  watcher_poll_progress
}

# Sets WATCHER_GONE_REASON and succeeds once this watcher's world is gone.
watcher_gone_reason() {
  if [ "$WATCH_HOME_EXISTED" -eq 1 ] && [ ! -d "$FM_HOME" ]; then
    WATCHER_GONE_REASON="home no longer exists: $FM_HOME"
  elif [ ! -d "$STATE" ]; then
    WATCHER_GONE_REASON="state directory no longer exists: $STATE"
  elif [ ! -e "$WATCH_LOCK/pid" ]; then
    WATCHER_GONE_REASON="state directory was torn down (singleton lock removed): $STATE"
  elif [ ! -d "$SCRIPT_DIR" ]; then
    WATCHER_GONE_REASON="code root no longer exists: $SCRIPT_DIR"
  else
    return 1
  fi
}

# A step can fail because the world vanished after the last check, such as a
# read of the singleton lock just as the state directory goes. That exit gives
# the same reason the check would have.
watcher_exit_report() {  # <exit status>
  [ "$1" -ne 0 ] && [ -z "${WATCHER_GONE_REPORTED:-}" ] && watcher_gone_reason || return 0
  echo "watcher: exiting - $WATCHER_GONE_REASON" >&2
}

watch_relay_results() {
  local path result reading message reason rc
  # The singleton watcher owns the read side. Keep an interrupted claim
  # ahead of its successor and never unlink the producer's next generation.
  for path in "$STATE"/*.relay-result.reading "$STATE"/*.relay-result; do
    [ -f "$path" ] && [ ! -L "$path" ] || continue
    result=${path%.reading}
    reading="$result.reading"
    if [ "$path" = "$result" ]; then
      [ ! -e "$reading" ] && [ ! -L "$reading" ] || continue
      mv -- "$result" "$reading" || return 1
    fi
    message=$(<"$reading") || return 1
    if status_is_captain_relevant "$message"; then
      reason="check: $message"
      rc=0
      watch_event_append_try check "$result" "$reason" || rc=$?
      [ "$rc" -ne 75 ] || return 0
      [ "$rc" -eq 0 ] || return 1
      rm -f -- "$reading" || return 1
      wake "$reason"
    else
      watch_info_record relay "$message"
      rm -f -- "$reading" || return 1
    fi
  done
}

# --- Main entry: the runtime below runs only when this file is executed as a
# script. When sourced (unit tests loading the functions above), return here
# before acquiring the singleton lock or entering the blocking loop.
if [ "${BASH_SOURCE[0]}" != "$0" ]; then
  return 0
fi

# FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS is validated here, at arm time, and an
# unusable value refuses to arm. This is deliberately NOT symmetry with the
# tunables above, which this watcher only defaults and never validates. The
# reason is specific: every supervision cycle runs `fm-procevent.sh reconcile`
# with its output and exit status discarded, and reconcile refuses an unusable
# window by name before it launches anything. Under this watcher that refusal
# is invisible - every cycle would exit early, no source would ever start, and
# the whole home would sit disarmed while presenting as supervised. A watcher
# that refuses to arm is loud through an existing, independent, proven path:
# the liveness guard's WATCHER DOWN banner in firstmate's own session. The
# message shape is reconcile's own, so the operator reads one refusal in both
# places. The refusal goes to stdout because bin/fm-watch-arm.sh relays the
# child's stdout and recognises `watcher: FAILED` as the typed failure line.
if ! fm_procevent_launch_confirm_seconds >/dev/null; then
  echo "watcher: FAILED - FM_PROCEVENT_LAUNCH_CONFIRM_SECONDS must be whole seconds from $FM_PROCEVENT_LAUNCH_CONFIRM_MIN_SECONDS to $FM_PROCEVENT_LAUNCH_CONFIRM_MAX_SECONDS"
  exit 1
fi

# evict_stalled_holder <pid>: retire a live lock holder whose beacon stalled past
# WATCHER_STALL_BOUND. The pid is signalled only while it still proves the
# lock's own recorded identity (fm_watcher_lock_matches_pid: this home, this
# script, and the starttime+cmdline proof the lock carries), so a recycled pid
# is never touched; TERM only, never KILL, and never a name or pattern match.
# Succeeds only once the holder has exited within the bounded wait.
evict_stalled_holder() {
  local pid=$1 i=0
  fm_watcher_lock_matches_pid "$STATE" "$WATCH_PATH" "$pid" "$FM_HOME" || return 1
  kill -TERM "$pid" 2>/dev/null || return 1
  while [ "$i" -lt 50 ] && fm_pid_alive "$pid"; do
    sleep 0.1
    i=$((i + 1))
  done
  ! fm_pid_alive "$pid"
}

EVICTED_PID=
EVICTED_BEAT_AGE=
BEAT="$STATE/.last-watcher-beat"
# A checkpoint can end while the watcher is still opening its recovery state.
# Release early claims on that path before the full-cycle cleanup takes over.
trap 'watcher_exit_report "$?"; fm_lock_release "$WATCH_LOCK"' EXIT
watcher_stop_signals
while ! fm_lock_try_acquire "$WATCH_LOCK"; do
  if [ -n "${FM_LOCK_HELD_PID:-}" ]; then
    if [ -e "$BEAT" ]; then
      beat_age=$(fm_path_age "$BEAT")
      if [ "$beat_age" -ge "$WATCHER_STALE_GRACE" ]; then
        # One eviction per arm: the retry re-reads the lock and beacon, so a
        # holder that exited leaves a dead-pid lock the normal reclaim takes,
        # and a rival arm that won first reads as a fresh running watcher.
        if [ -z "$EVICTED_PID" ] && [ "$beat_age" -ge "$WATCHER_STALL_BOUND" ] \
          && evict_stalled_holder "$FM_LOCK_HELD_PID"; then
          EVICTED_PID=$FM_LOCK_HELD_PID
          EVICTED_BEAT_AGE=$beat_age
          continue
        fi
        echo "watcher: lock held by live pid $FM_LOCK_HELD_PID but heartbeat is stale for ${beat_age}s (>${WATCHER_STALE_GRACE}s); inspect or stop that watcher before re-arming." >&2
        exit 1
      fi
    elif [ "$(fm_path_age "$WATCH_LOCK")" -ge "$WATCHER_STALE_GRACE" ]; then
      echo "watcher: lock held by live pid $FM_LOCK_HELD_PID but no heartbeat exists; inspect or stop that watcher before re-arming." >&2
      exit 1
    fi
    echo "watcher: already running pid $FM_LOCK_HELD_PID"
  else
    echo "watcher: already running"
  fi
  exit 0
done
if [ -n "$EVICTED_PID" ]; then
  echo "watcher: replaced stalled pid $EVICTED_PID (beacon ${EVICTED_BEAT_AGE}s past hard bound ${WATCHER_STALL_BOUND}s)"
fi
WATCHER_RECOVERY_PENDING=0
WATCHER_DEFERRED_STALE_ROWS=''
if [ -n "${FM_LOCK_RECOVERED_PID:-}" ]; then
  WATCHER_RECOVERY_PENDING=1
fi
if [ "${FM_WATCH_HANDLING_SUCCESSOR:-0}" != 1 ] \
  && [ "${FM_WATCH_FOREGROUND_CHECKPOINT:-0}" != 1 ]; then
  if ! fm_recovery_marker_reopen_announced "$WATCHER_DOWNTIME_MARKER"; then
    trap - EXIT
    echo "watcher: recovery state could not be reopened safely; retaining stale lock evidence" >&2
    exit 1
  fi
fi
if ! fm_recovery_marker_arm_check "$WATCHER_DOWNTIME_MARKER"; then
  trap - EXIT
  echo "watcher: recovery state could not be consumed safely; retaining stale lock evidence" >&2
  exit 1
fi
if [ "${FM_WATCH_HANDLING_SUCCESSOR:-0}" = 1 ]; then
  WATCHER_RECOVERY_PENDING=0
elif [ "$FM_RECOVERY_MARKER_ACTION" = recover ]; then
  WATCHER_RECOVERY_PENDING=1
fi
# The registered owner schedules publication independently of the wake beacon.
# Retain pending changes while the builder is busy or cooling down. A restart
# sees the same request and attempt files, so rearming does not reset spacing.
HOME_SUMMARY_PID=
HOME_SUMMARY_REQUEST="$STATE/.home-summary-request"
HOME_SUMMARY_ATTEMPT="$STATE/.home-summary-attempt"
home_summary_changed() {
  [ -f "$FM_HOME/.fm-secondmate-home" ] || return 0
  touch "$HOME_SUMMARY_REQUEST" 2>/dev/null || return 0
  home_summary_refresh_tick
}
home_summary_refresh_tick() {
  local spacing=60 run_start run_end
  [ -f "$FM_HOME/.fm-secondmate-home" ] || return 0
  if [ -n "$HOME_SUMMARY_PID" ]; then
    kill -0 "$HOME_SUMMARY_PID" 2>/dev/null && return 0
    wait "$HOME_SUMMARY_PID" 2>/dev/null || true
    HOME_SUMMARY_PID=
  fi
  if [ ! -f "$HOME_SUMMARY_REQUEST" ] && [ -f "$STATE/home-summary.json" ] &&
    [ "$(age_of "$STATE/home-summary.json")" -lt "$HOME_SUMMARY_INTERVAL" ]; then
    return 0
  fi
  [ "$HOME_SUMMARY_INTERVAL" -ge "$spacing" ] || spacing=$HOME_SUMMARY_INTERVAL
  [ "$(age_of "$HOME_SUMMARY_ATTEMPT")" -ge "$spacing" ] || return 0
  # On a loaded host, give the last builder's lock duration back as idle time.
  if [ -f "$STATE/.home-summary-last-run" ] &&
    read -r run_start run_end 2>/dev/null < "$STATE/.home-summary-last-run" &&
    [[ "$run_start" =~ ^[0-9]+$ ]] && [[ "$run_end" =~ ^[0-9]+$ ]] &&
    [ $((run_end - run_start)) -gt "$(age_of "$STATE/.home-summary-last-run")" ]; then
    return 0
  fi
  touch "$HOME_SUMMARY_ATTEMPT" 2>/dev/null || return 0
  rm -f -- "$HOME_SUMMARY_REQUEST" || return 0
  # The writer retains its cross-process lock, publication deadline and log.
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_HOME_SUMMARY_IF_IDLE=1 FM_HOME_SUMMARY_TIMEOUT=${FM_HOME_SUMMARY_TIMEOUT:-600} \
    "$SCRIPT_DIR/fm-home-summary-refresh.sh" --best-effort </dev/null >/dev/null 2>&1 &
  HOME_SUMMARY_PID=$!
}

# Opt-in lane capacity facts (docs/configuration.md "Lane capacity"): publish
# state/lane-capacity.json detached for the same beacon-freshness reason as the
# home summary above. bin/fm-capacity.sh's header owns the document.
LANE_CAPACITY_PID=
lane_capacity_publish_detached() {
  if [ -n "$LANE_CAPACITY_PID" ]; then
    if kill -0 "$LANE_CAPACITY_PID" 2>/dev/null; then
      return 0
    fi
    wait "$LANE_CAPACITY_PID" 2>/dev/null || true
    LANE_CAPACITY_PID=
  fi
  FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG \
    "$SCRIPT_DIR/fm-capacity.sh" --publish </dev/null >/dev/null 2>&1 &
  LANE_CAPACITY_PID=$!
}

RECONCILE_REQUEST_PID=
reconcile_requests_pending() {
  local request
  [ -d "$STATE/reconcile-notify" ] && [ ! -L "$STATE/reconcile-notify" ] || return 1
  for request in \
    "$STATE/reconcile-notify"/.processing-request-*.json \
    "$STATE/reconcile-notify"/request-*.json; do
    [ -f "$request" ] && [ ! -L "$request" ] && return 0
  done
  return 1
}

reconcile_requests_detached() {
  if [ -n "$RECONCILE_REQUEST_PID" ]; then
    if kill -0 "$RECONCILE_REQUEST_PID" 2>/dev/null; then
      return 0
    fi
    if ! wait "$RECONCILE_REQUEST_PID" 2>/dev/null; then
      triage_log "secondmate reconcile notify request deferred"
    fi
    RECONCILE_REQUEST_PID=
  fi
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$SCRIPT_DIR/fm-secondmate-reconcile.sh" process-requests </dev/null >/dev/null 2>&1 &
  RECONCILE_REQUEST_PID=$!
}

PR_POLL_CONTROL_LOCK=
PR_POLL_PUBLISH_LOCK=

pr_poll_control_release() {
  [ -z "$PR_POLL_CONTROL_LOCK" ] || fm_lock_release "$PR_POLL_CONTROL_LOCK" || return 1
  PR_POLL_CONTROL_LOCK=
}

pr_poll_publish_release() {
  [ -z "$PR_POLL_PUBLISH_LOCK" ] || fm_lock_release "$PR_POLL_PUBLISH_LOCK" || return 1
  PR_POLL_PUBLISH_LOCK=
}

# A foreground checkpoint reaching its bound with nothing to deliver is the
# protocol working, not downtime. docs/watcher-continuity.md "Generation reuse"
# owns the rule; a stop before the bound still publishes downtime like any close.
checkpoint_closed_quietly() {
  [ -n "${FM_WATCH_CHECKPOINT_DEADLINE:-}" ] && [ -z "${FM_WATCH_DELIVERED_REASON:-}" ] \
    && [ "$(date +%s)" -ge "$FM_WATCH_CHECKPOINT_DEADLINE" ] \
    && fm_recovery_marker_read "$WATCHER_DOWNTIME_MARKER"
}

watcher_cleanup() {
  local poll_rc=$? cleanup_status=0 owns_lock=0 transition=release-lock stage_pid stage_parent
  watcher_exit_report "$poll_rc"
  watcher_record_phase "$poll_rc"
  # Bash may enter EXIT on TERM with the interrupted command's status (even
  # zero). Only a delivered wake or a completed checkpoint transfers the check.
  if [ -z "${FM_WATCH_DELIVERED_REASON:-}" ] && ! checkpoint_closed_quietly; then
    # The secondmate observer can own a blocked pane capture just like the
    # pane observer. Let its EXIT handler reap the capture group and lock.
    for stage_pid in "${WATCHER_STAGE_PID_checks:-}" "${WATCHER_STAGE_PID_panes:-}" \
      "${WATCHER_STAGE_PID_secondmates:-}"; do
      [ -n "$stage_pid" ] || continue
      # The last producer may have already exited and its PID been reused.
      read -r stage_parent < <(ps -o ppid= -p "$stage_pid" 2>/dev/null) || continue
      [ "$stage_parent" = "$WATCHER_PID" ] || continue
      kill -TERM "$stage_pid" 2>/dev/null || true
      wait "$stage_pid" 2>/dev/null || true
    done
  fi
  pr_poll_publish_release || cleanup_status=1
  pr_poll_control_release || cleanup_status=1
  if [ "$(cat "$WATCH_LOCK/pid" 2>/dev/null || true)" = "${WATCHER_PID:-}" ]; then
    owns_lock=1
    if [ "${WATCHER_RECOVERY_PENDING:-0}" -eq 1 ] \
      && [ "${FM_WATCH_DELIVERED_REASON:-}" = "check: rearm-resurface" ]; then
      transition='release-lock-existing'
    elif checkpoint_closed_quietly; then
      transition='release-lock-existing'
    fi
  fi
  fm_active_check_stop || cleanup_status=1
  fm_check_output_cleanup
  fm_capture_output_cleanup
  fm_custom_check_snapshot_cleanup
  if [ "$owns_lock" -eq 1 ] \
    && ! fm_recovery_transition "$WATCHER_DOWNTIME_MARKER" "$transition" "$WATCH_LOCK" \
      downtime "$CLEANUP_LOCK_BOUND"; then
    echo "watcher: recovery state could not be persisted; retaining stale lock evidence" >&2
    cleanup_status=1
  fi
  return "$cleanup_status"
}
trap watcher_cleanup EXIT
# This watcher's own pid, as recorded in the lock by fm_lock_claim (which writes
# ${BASHPID:-$$} from this same main shell). Read directly, never via a command
# substitution, so it matches the stored holder pid for the self-eviction check.
WATCHER_PID=${BASHPID:-$$}
printf '%s\n' "$FM_HOME" > "$WATCH_LOCK/fm-home" || true
printf '%s\n' "$WATCH_PATH" > "$WATCH_LOCK/watcher-path" || true
# shellcheck disable=SC2034 # Consumed by wake() in the separately linted transition owner.
FM_WATCH_DELIVERY_PID=$WATCHER_PID
FM_WATCH_DELIVERY_IDENTITY=$(fm_pid_identity "$WATCHER_PID" 2>/dev/null || true)
printf '%s\n' "$FM_WATCH_DELIVERY_IDENTITY" > "$WATCH_LOCK/pid-identity" 2>/dev/null || true

[ -e "$STATE/.last-heartbeat" ] || touch "$STATE/.last-heartbeat"

# Shared by both the first-notification and already-notified paths below so
# the retirement sequence (bin/fm-pr-lib.sh) is stated once.
retire_merged_pr_poll() {  # <id>
  local id=$1
  if fm_pr_poll_retirement_publish "$STATE" "$id" "$SCRIPT_DIR/fm-pr-poll.sh" merged; then
    fm_pr_poll_retirement_recover_one "$STATE" "$id" "$SCRIPT_DIR/fm-pr-poll.sh" \
      || triage_log "merged PR poll retirement remains recoverable for $id"
  else
    triage_log "merged PR poll retirement deferred because its canonical snapshot changed for $id"
  fi
}

# A poll armed before a state volume remount can fail capture only because its
# registration names the old device number; bin/fm-pr-lib.sh
# fm_pr_poll_registration_rerecord_device owns the proof and the rewrite.
# Returns 0 when a re-record was attempted under the control lock, so the caller
# captures again whatever the outcome: a concurrent re-arm may have published a
# valid poll instead, and the strict capture decides either way.
rerecord_device_shifted_pr_poll() {  # <id>
  local id=$1
  fm_pr_poll_registration_device_shifted "$STATE" "$id" "$SCRIPT_DIR/fm-pr-poll.sh" || return 1
  PR_POLL_CONTROL_LOCK="$STATE/.control-$id.lock"
  fm_lock_acquire_wait "$PR_POLL_CONTROL_LOCK" || exit 1
  PR_POLL_PUBLISH_LOCK="$STATE/.pr-poll-publish-$id.lock"
  fm_lock_acquire_wait "$PR_POLL_PUBLISH_LOCK" || exit 1
  if fm_pr_poll_registration_rerecord_device "$STATE" "$id" "$SCRIPT_DIR/fm-pr-poll.sh"; then
    triage_log "re-recorded PR poll identity for $id after its state volume device number changed"
  else
    triage_log "PR poll identity for $id was not re-recorded; the locked proof or rewrite did not hold"
  fi
  pr_poll_publish_release || exit 1
  pr_poll_control_release || exit 1
  return 0
}

watcher_require_home() {
  # Home-gone exit: a deleted home, state directory, or code root means this
  # watcher's world is gone (a torn-down temporary home or a discarded
  # disposable checkout). Exit with a logged reason rather than writing state
  # into nothing, or into a live home from a checkout that no longer exists.
  # A detached helper this watcher started (home-summary refresh, reconcile)
  # can recreate a deleted state directory before the next poll, so a lock
  # with no holder at all is read as the same teardown: only a fresh watcher
  # ever recreates the lock, and that case is the self-eviction below.
  # Scoped to this process alone: no other watcher is signalled.
  watcher_gone_reason || return 0
  echo "watcher: exiting - $WATCHER_GONE_REASON" >&2
  WATCHER_GONE_REPORTED=1
  exit 1
}

# An unreadable downtime marker refused every publication while it stood, so
# no queue or record shows what that downtime lost: the primary reconciles it.
recovery_needs_main() {
  local rc=0
  [ "${FM_RECOVERY_MARKER_UNREADABLE:-0}" != 1 ] || return 0
  main_has_eligible_queued_row && return 0
  away_record_present && return 1
  FM_BRANCH_OUTCOME_TRY_LOCK=1 fm_supervision_main_clear "$FM_HOME" "$STATE" || rc=$?
  case "$rc" in 0) return 1 ;; 75) return 75 ;; *) return 0 ;; esac
}

# Leave a busy recovery episode intact for the next poll.
watcher_recovery_poll() {  # [first eligible row]
  local rc=0
  fm_recovery_marker_arm_check "$WATCHER_DOWNTIME_MARKER" try || rc=$?
  case "$rc" in
    0)
      # This watcher saw the exact row held and did not offer it. A due
      # recheck can be its first delivery even when downtime was announced.
      # Never reopen a handling handoff or inherit this proof on restart.
      if [ -n "${1:-}" ] && [ "$FM_RECOVERY_MARKER_ACTION" = wait ] &&
        [[ "$FM_RECOVERY_MARKER_TOKEN" = announced:downtime:* && " ${WATCHER_DEFERRED_STALE_ROWS:-}" = *" $1 "* ]]; then
        FM_RECOVERY_MARKER_ACTION=recover
      fi
      return 0 ;;
    75) return 1 ;;
    *)
      watcher_require_home
      echo "watcher: recovery state could not be consumed safely" >&2
      exit 1 ;;
  esac
}

resurface_after_downtime() {  # [priority: offer existing due rows only]
  local rc=0 priority=${1:-} candidate=''
  if [ "$priority" = priority ]; then
    if ! main_has_eligible_queued_row; then
      WATCHER_DEFERRED_STALE_ROWS=$FM_WAKE_HELD_STALE_ROWS
      fm_wake_clock_observe "$FM_WAKE_CLOCK_OBSERVATIONS" || true
      return 0
    fi
    candidate=$FM_PRIMARY_WAKE_ROW
  fi
  # A result can arrive after the poll's first adapter scan. Give its owner
  # another look after the locked recovery decision, before a generic wake.
  # Handling successors already have a predecessor-delivered wake on the way.
  # Re-announcing from this cycle is what turned a lost handshake into an
  # unbounded recovery loop. A handled host turn explicitly settles its
  # handoff after consuming the predecessor's rows, making any row left for
  # main a recoverable downtime episode.
  if [ "${FM_WATCH_HANDLING_SUCCESSOR:-0}" = 1 ]; then
    if [ "$WATCHER_RECOVERY_PENDING" -ne 1 ]; then
      watcher_recovery_poll "$candidate" || return 0
      [ "$FM_RECOVERY_MARKER_ACTION" = recover ] || return 0
    fi
    recovery_needs_main || rc=$?
    case "$rc" in
      75) WATCHER_RECOVERY_PENDING=1; return 0 ;;
      0) WATCHER_RECOVERY_PENDING=0 ;;
      *) WATCHER_RECOVERY_PENDING=0; return 0 ;;
    esac
    if [ "$priority" != priority ]; then
      procevent_surface_queued
    elif [ "${FM_PRIMARY_WAKE_PROCESS_EVENT:-0}" = 1 ]; then
      procevent_surface_published
    fi
    watcher_stage_results || exit 1
    wake "check: rearm-resurface"
    return 0
  fi
  if [ "$WATCHER_RECOVERY_PENDING" -ne 1 ]; then
    watcher_recovery_poll "$candidate" || return 0
    # A previously offered row waits for acknowledgement.
    [ "$FM_RECOVERY_MARKER_ACTION" != wait ] || return 0
    [ "$FM_RECOVERY_MARKER_ACTION" = recover ] || main_has_eligible_queued_row || return 0
  fi
  if main_has_eligible_queued_row; then
    fm_wake_clock_observe "$FM_WAKE_CLOCK_OBSERVATIONS" || true
    [ "$FM_PRIMARY_WAKE_PROCESS_EVENT" = 0 ] || procevent_surface_published
    watcher_stage_results || exit 1
    wake "check: rearm-resurface"
    return 0
  fi
  fm_wake_clock_observe "$FM_WAKE_CLOCK_OBSERVATIONS" || true
  [ "$priority" != priority ] || return 0
  procevent_surface_queued
  recovery_needs_main || rc=$?
  if [ "$rc" -eq 75 ]; then
    WATCHER_RECOVERY_PENDING=1
    return 0
  fi
  if [ "$rc" -eq 0 ]; then
    watcher_stage_results || exit 1
    wake "check: rearm-resurface"
  fi
  if [ "$WATCHER_RECOVERY_PENDING" -eq 1 ] && [ -n "$(scan_open_decisions_incremental "$STATE")" ]; then
    # shellcheck disable=SC2034 # Read by fm-push-transition-lib.sh, sourced behind a lint boundary.
    FM_WATCH_RECOVERY_DECISIONS=1
    wake "check: rearm-resurface"
  fi
  watch_info_record recovery "watcher rearmed; no immediate queued event delivered"
  WATCHER_RECOVERY_PENDING=0 FM_RECOVERY_MARKER_UNREADABLE=0
}

process_signals() {
  # shellcheck disable=SC2034 # One operator snapshot per batch.
  local fm_notice_scope='' fm_task_notice_paused_seen=' '
  local pending_signals rc
  # Give a final status and its trailing turn-end one grace period to
  # coalesce. Later writes join this batch without pushing its deadline out.
  pending_signals=$(scan_signals)
  signal_grace_pending "$pending_signals" SIGNAL_GRACE_DUE_AT && return 0
  if [ -n "$pending_signals" ]; then
    home_summary_changed
    files=""
    while IFS=$'\t' read -r sf sig f; do
      [ -n "$sf" ] || continue
      case " $files " in *" $f "*) ;; *) files="$files $f" ;; esac
    done <<EOF
$pending_signals
EOF
    reason="signal:$files"
    # Classified status requests/results enter the action queue.
    # Routine progress remains informational.
    FM_SIGNAL_SURFACE_ENDPOINTS=''
    FM_SIGNAL_NEEDS_DECISION_FILES=''
    # shellcheck disable=SC2086  # $files is a space-separated status-path list (ids carry no spaces)
    signal_files_actionable $files
    signal_actionable=$?
    # A decision-owned file's queued row payload is marked "needs-decision:"
    # instead of the ordinary "signal:" below (other files in the same batch
    # keep the ordinary payload). The wake reason line itself, and every
    # harness-arm consumer that pattern-matches it, stays byte-identical -
    # only the per-row payload changes. Two readers branch on that payload:
    # docs/supervision-branch.md's Pi-only branch dispatcher, to keep a
    # decision-owned row off the supervision branch (fm-branch-dispatch.ts,
    # fm-primary-pi-watch.ts), and the away daemon, whose handle_durable_wakes
    # passes it to handle_wake (see the comment above handle_wake in
    # bin/fm-supervise-daemon.sh).
    # shellcheck disable=SC2086  # same space-separated status-path list
    if [ "$signal_actionable" -eq 0 ]; then
      # A busy publisher must not delay other work in this round. Advance
      # only signatures whose publication was processed before contention.
      fm_lock_try_acquire "$FM_WAKE_QUEUE_LOCK" || return 0
      rc=0
      queued_signal_files=''
      while IFS=$'\t' read -r sf sig f; do
        [ -n "$sf" ] || continue
        case " $FM_SIGNAL_ACTIONABLE_FILES " in
          *" $f "*) ;;
          *) watch_info_record signal "$f"; continue ;;
        esac
        case " $queued_signal_files " in *" $f "*) continue ;; esac
        file_reason="$reason"
        progress_pending=$(cat "$STATE/.progress-reconciliation" 2>/dev/null || true)
        case " $FM_SIGNAL_NEEDS_DECISION_FILES " in *" $f "*) file_reason="needs-decision:$files" ;; esac
        case " $FM_SIGNAL_ERROR_FILES " in *" $f "*) file_reason="needs-decision: status-error: $f" ;; esac
        [ -z "$progress_pending" ] || file_reason="$file_reason; progress reconciliation: $progress_pending"
        if watch_queued_event_actionable signal "${f##*/}" "$file_reason" ||
          [ "${FM_WAKE_ROW_STATE:-}" = held ]; then
          # A scope change defers delivery, not the original evidence.
          fm_wake_append_locked signal "${f##*/}" "$file_reason" try || rc=$?
          [ "$rc" -ne 75 ] || break
          if [ "$rc" -ne 0 ]; then
            fm_lock_release "$FM_WAKE_QUEUE_LOCK"
            exit 1
          fi
        fi
        queued_signal_files="$queued_signal_files $f"
      done <<EOF
$pending_signals
EOF
      fm_lock_release "$FM_WAKE_QUEUE_LOCK" || exit 1
      if [ "$rc" -eq 75 ] && [ -z "$queued_signal_files" ]; then return 0; fi
      # The wake signature advances for every file in this batch, including one
      # whose span could not be classified: it has now been reported, and this is
      # what bounds an unreadable log to one report per distinct file state. Only
      # a SUCCESSFULLY classified log commits a classification position below, so
      # an unreadable log's content is still classified once it becomes readable.
      while IFS=$'\t' read -r sf sig f; do
        [ -n "$sf" ] || continue
        case "$rc: $queued_signal_files " in 75:*" $f "*) ;; 75:*) continue ;; esac
        fm_wake_status_reported_commit "$STATE" "$f" "$sig" || true
        mark_surface_reported "$f" "$sig" || true
      done <<EOF
$pending_signals
EOF
      while IFS=$'\t' read -r f surface_end surface_ident; do
        [ -n "$f" ] || continue
        case "$rc: $queued_signal_files " in 75:*" $f "*) ;; 75:*) continue ;; esac
        fm_wake_status_seen_commit "$STATE" "$f" "$surface_end" "$surface_ident" || true
      done <<EOF
$FM_SIGNAL_SURFACE_ENDPOINTS
EOF
      wake "$reason"
    else
      signal_commit_error=0
      while IFS=$'\t' read -r f surface_end surface_ident; do
        [ -n "$f" ] || continue
        fm_wake_status_seen_commit "$STATE" "$f" "$surface_end" "$surface_ident" \
          || signal_commit_error=1
      done <<EOF
$FM_SIGNAL_SURFACE_ENDPOINTS
EOF
      if [ "$signal_commit_error" -ne 0 ]; then
        while IFS=$'\t' read -r sf sig f; do
          [ -n "$sf" ] || continue
          rc=0
          watch_event_append_try check status-bookkeeping "check: status bookkeeping failed: $f" || rc=$?
          [ "$rc" -ne 75 ] || return 0
          [ "$rc" -eq 0 ] || exit 1
        done <<EOF
$pending_signals
EOF
        wake "check: status bookkeeping failed"
      fi
      watch_info_record signal "$reason"
    fi
  fi

}

pane_observation_pass() {
  local pane_index pane_meta current_meta pane_backend current_gen observed_gen=''
  # Stamped at the start: a pass a wake ends still counts, and the next one
  # absorbs what this one reported and reaches the panes after it.
  touch "$STATE/.pane-observed"
  # Layer 1 backbone: pane staleness. Two consecutive identical hashes with no busy
  # signature means the crewmate finished, is waiting, or is wedged. Each distinct
  # stale hash is surfaced, absorbed, or timed toward escalation once (.stale-*
  # remembers the hash already classified, or the declaration a busy pane's
  # crossed turn bound already handed to the away-mode daemon).
  fm_backend_meta_window_index "$STATE" pane_index
  while IFS= read -r w; do
    watcher_poll_progress
    fm_backend_meta_from_index "$pane_index" "$w" pane_meta ||
      fm_backend_meta_for_window "$w" "$STATE" pane_meta || continue
    task=${pane_meta##*/}; task=${task%.meta}
    fm_meta_get "$pane_meta" kind kind
    kind=${kind:-ship}
    fm_meta_get "$pane_meta" backend pane_backend
    pane_backend=${pane_backend:-tmux}
    if task_lifecycle_busy "$task" || [ -f "$STATE/$task.parked" ]; then
      watch_info_record lifecycle "$task: endpoint observation deferred to its current lifecycle owner"
      continue
    fi
    fm_meta_get "$pane_meta" busy_gen observed_gen
    agent_state=unknown
    if [ "$kind" != secondmate ]; then
      agent_state=$(fm_backend_agent_state "$pane_backend" "$w" 2>/dev/null) || agent_state=unknown
    fi
    # Do not publish a probe spanning a launch/park/close. Re-read only the
    # endpoint's existing ownership/generation, not unrelated metadata fields.
    if task_lifecycle_busy "$task" || [ -f "$STATE/$task.parked" ] ||
      ! fm_backend_meta_for_window "$w" "$STATE" current_meta ||
      [ "$current_meta" != "$pane_meta" ] || {
        fm_meta_get "$pane_meta" busy_gen current_gen
        [ "$current_gen" != "$observed_gen" ]
      }; then
      watch_info_record lifecycle "$task: endpoint changed while being observed"
      continue
    fi
    # Steering-inbox loss detection runs before the secondmate stale
    # exemption below, because a mate's steers land in an inbox too.
    [ -z "$task" ] || inbox_steer_check "$w" "$task"
    window_key "$w" key
    status_declared_wait_line "$STATE/$task.status" last
    if ! status_is_paused_or_captain_held "$last" && [ -e "$STATE/.paused-$key" ]; then
      clear_pause_tracking "$key"
    fi
    # An idle secondmate endpoint is healthy by design, so a mate is admitted to
    # the pane-stale path ONLY to honor a status-declared wait's bounded
    # re-surface. This gate reads the shared predicate rather than the pause verb
    # alone so it includes a declared `captain-held` status. A hold recorded only
    # in the backlog while the mate still says `working:` or `done:` is outside
    # this guard: reaching it would require backlog reads for windows this gate
    # deliberately skips, putting that read on the ordinary poll hot path.
    if [ "$kind" = secondmate ] && ! status_is_paused_or_captain_held "$last"; then
      continue
    fi
    # Endpoint loss is independent of rendering: a removed panel cannot be
    # captured, and a dead agent can leave a busy-looking or changing display.
    # Probe the recorded endpoint before capture or any pane-hash/busy gate.
    if [ "$kind" != secondmate ]; then
      case "$agent_state" in
        dead|missing)
          h=$(cat "$STATE/.hash-$key" 2>/dev/null || printf '%s' "$agent_state")
          generation=$(fm_busy_current_gen "$STATE" "$task") || generation=$h
          worker_dead_relaunch "$task" "$kind" "$generation" "$w" || \
            wedge_dead_record "$w" "$STATE/.stale-since-$key" stale 0 "$h" "$task" "$agent_state"
          continue
          ;;
        alive)
          watch_remove_markers "$STATE/.dead-reported-$key" "$STATE/.worker-relaunch-incarnation-$task"
          [ -z "$task" ] || fm_obligation_clear "stale-$task" ;;
      esac
    fi
    # The declaration explains waiting without inspecting rendered busy text,
    # elapsed idle time, harness, or away posture. Actual loss was checked above.
    if status_is_paused_or_captain_held "$last"; then
      h=$(cat "$STATE/.hash-$key" 2>/dev/null || printf 'declared-wait')
      handle_paused_stale "$w" "$task" "$h"
      continue
    fi
    watcher_capture "$pane_backend" "$w" 40 "fm-$task" || continue
    tail40=$WATCHER_CAPTURE
    # The matcher is already defined in this shell. It reads the capture this
    # poll already takes, and a miss drops a name the away daemon saved.
    dialog=$(fm_composer_blocking_dialog "$tail40") || dialog=
    [ -n "$dialog" ] || clear_dialog_suffix "$task"
    h=$(printf '%s' "$tail40" | hash_pane)
    hf="$STATE/.hash-$key"
    cf="$STATE/.count-$key"
    sf="$STATE/.stale-$key"
    ssf="$STATE/.stale-since-$key"
    ewf="$STATE/.wedge-escalations-$key"
    pf="$STATE/.paused-$key"   # flag: this key's stale is using the bounded pause cadence
    prev=$(cat "$hf" 2>/dev/null || true)
    # Busy match: a backend's native semantic state when available (herdr), else
    # the last 6 non-blank lines only (the TUI footer area, where every verified
    # harness renders its busy indicator) so busy-looking strings in displayed
    # content cannot suppress stale detection. Read once per window per poll and
    # reused below so a busy verdict is consistent within one cycle.
    if window_is_busy "$w" "$tail40" "$task"; then
      busy_now=0
      # Execution starts a new interval even if its display bytes never change.
      watch_remove_markers "$sf"
    else
      busy_now=1
    fi
    if [ "$busy_now" -ne 0 ] && [ "$kind" != secondmate ] && worker_owns_waiting_job "$task" "$kind"; then
      wedge_episode_end "$key"
      clear_write_tracking "$key"
      continue
    fi
    if [ "$h" = "$prev" ]; then
      n=$(( $(cat "$cf" 2>/dev/null || echo 0) + 1 ))
      echo "$n" > "$cf"
      if [ "$n" -ge 2 ] && [ "$busy_now" -ne 0 ]; then
        if [ "$kind" = secondmate ]; then
          case "$(pause_state_class "$w" "$task")" in
            paused) handle_paused_stale "$w" "$task" "$h" ;;
            *)      clear_pause_tracking "$key" ;;
          esac
          continue
        fi
        # A verified idle turn can need supervision even when process-level
        # liveness is unreadable. Unknown activity alone still proves no stop.
        if { [ "$agent_state" != alive ] \
          && [ "${WINDOW_BUSY_VERDICT%% *}" != idle ] \
          && { [ ! -e "$CONFIG/turnend-churn-absorb" ] || [ ! -e "$STATE/.churn-since-$key" ]; }; } \
          || watch_task_finished "$task" || status_is_paused_or_captain_held "$last"; then
          printf '%s' "$h" > "$sf"
          wedge_episode_end "$key"
          clear_write_tracking "$key"
          continue
        fi
        if [ "$agent_state" = alive ] && [ -z "$dialog" ] && ! afk_present &&
          codex_idle_review "$task" "$w"; then
          continue
        fi
        if afk_present; then
          # Daemon owns triage: one-shot per distinct stale hash, as before,
          # except that a captain-held pane is never handed over while the
          # away-posture record exists (captain_held_silenced).
          if captain_held_silenced "$last"; then
            printf '%s' "$h" > "$sf"
            triage_log "absorbed stale (captain-held, never rechecked while the away-posture record exists): $w"
          elif [ "$(cat "$sf" 2>/dev/null || true)" != "$h" ]; then
            stale_reason=$(stale_reason_naming_dialog "stale: $w" "$dialog")
            watch_event_append stale "$w" "$stale_reason" || exit 1
            printf '%s' "$h" > "$sf"
            _wedge_cap_markers_clear "$key"
            wake "$stale_reason"
          fi
        elif stale_is_terminal "$w" "$STATE"; then
          # The log's latest status event is captain-relevant - but that alone is not
          # proof the crew is actually done: a crew's own status log gets no
          # new entry once firstmate hands it to a no-mistakes validation
          # (SUPERVISOR.md's sparse status-reporting contract), so the log can
          # keep showing a "done:"/needs-decision/blocked leftover from
          # BEFORE that validation started for the run's entire (possibly
          # many-minutes) duration, while stale_is_terminal - which has no
          # run-step awareness - keeps reporting it as still-current on every
          # poll. Root cause of the 2026-07 herdr false-surface incidents: a
          # validating crew was surfaced as stale every few minutes despite an
          # actively-running pipeline, purely because of this stale leftover
          # line. On a NEW hash, give an active run/busy pane (the same
          # authoritative source fm-crew-state.sh itself already prioritizes
          # over the log) a chance to override before trusting the log.
          if [ "$(cat "$sf" 2>/dev/null || true)" != "$h" ]; then
            if crew_is_provably_working "$(window_to_task "$w" "$STATE")"; then
              printf '%s' "$h" > "$sf"
              # Pre-cap shape kept the count here (keep-count contract).
              wedge_episode_end "$key" 0 1
              date +%s > "$ssf"
              clear_write_tracking "$key"
              triage_log "absorbed stale (provably working, overriding a stale captain-relevant status): $w"
            elif captain_call_stale_bound "$key" "$task"; then
              # The line is captain-relevant and stays so, but the backlog says
              # the captain already holds this work: further NEW pane hashes with
              # the same status-log state have nothing to add while they are
              # deciding. Only that new-hash repetition is bounded - the first
              # sight already alarmed, a new hash inside the window is absorbed,
              # and a new hash after it alarms again. A stable hash stays as inert
              # here as it already was after a first terminal alarm.
              printf '%s' "$h" > "$sf"
              # Pre-cap shape kept the count here (keep-count contract).
              wedge_episode_end "$key" 0 1
              clear_write_tracking "$key"
              triage_log "absorbed stale (open captain call already surfaced for this status): $w"
            else
              stale_reason=$(stale_reason_naming_dialog "stale: $w" "$dialog")
              watch_event_append stale "$w" "$stale_reason" || exit 1
              stale_wait_record "$key"
              printf '%s' "$h" > "$sf"
              # Pre-cap shape kept the count here (keep-count contract).
              wedge_episode_end "$key" 0 1
              clear_write_tracking "$key"
              wake "$stale_reason"
            fi
          elif [ -e "$ssf" ] \
            || { [ "$FM_WEDGE_MAX_ESCALATIONS" -gt 0 ] && [ -e "$STATE/.wedge-permanent-$key" ]; }; then
            # This exact hash was already overridden as provably-working - keep
            # treating it that way without re-reading the crew state every poll,
            # and without letting the still-captain-relevant log line re-surface
            # it. A fired cap is the other way this hash belongs on the ladder:
            # the cap fire ends the episode and so drops this wedge timer, but
            # it keeps the window silent, so the marker it left standing is the
            # record that this hash is still the ladder's. Re-entering through it
            # is what keeps the dead-record probe consulted for the rest of the
            # horizon, on this route as on the three that reach the ladder
            # unconditionally. The gate asks whether that marker is there, not
            # how old it is: the horizon belongs to the ladder, which reads the
            # marker itself, so an elapsed horizon hands the window back to the
            # ordinary escalation ladder through this same gate. The cap being
            # configured is what keeps a leftover marker from holding a window
            # here once the operator has turned the cap back off.
            wedge_timer_check "$w" "$ssf" "stale (overridden terminal status)" "$ewf" "$task" "$h" "$dialog" "$agent_state"
          fi
          # else: already surfaced as genuinely terminal on a prior poll of
          # this same hash - nothing left to do (matches the original,
          # unmodified terminal-status behavior).
        else
          # Non-terminal stale: a crew gone quiet without a captain-relevant status.
          # Decided once per distinct stale hash (the costly state reads run only
          # on first sight, never every poll) via pause_state_class, which returns:
          #   - working: an actively-running pipeline legitimately sits on a static
          #     pane (e.g. waiting on CI), so absorb and start the wedge timer so a
          #     genuinely frozen run still escalates past STALE_ESCALATE_SECS;
          #   - paused: a declared wait pause_state_class admits (its header owns which
          #     liveness evidence each kind of crew must supply), so absorb on the long
          #     PAUSE_RESURFACE_SECS cadence instead of wedge-escalating;
          #   - none: no running pipeline, no exact busy verdict, no admitted declared wait.
          #     Surface immediately so firstmate inspects the inconclusive state
          #     (it may be done via an interactive menu that wrote no done: status,
          #     waiting on a decision, or wedged) instead of leaving the finish to
          #     wait out the timer.
          if [ "$(cat "$sf" 2>/dev/null || true)" != "$h" ]; then
            task=$(window_to_task "$w" "$STATE")
            case "$(pause_state_class "$w" "$task")" in
              working)
                clear_pause_tracking "$key"
                printf '%s' "$h" > "$sf"
                # The pre-cap shape reset the count here too, through
                # clear_pause_tracking, so this route is not a keep-count site.
                wedge_episode_end "$key"
                date +%s > "$ssf"
                triage_log "absorbed non-terminal stale (provably working): $w"
                ;;
              paused)
                handle_paused_stale "$w" "$task" "$h"
                ;;
              *)
                surface_nonterminal_stale "$w" "$h" "$dialog"
                ;;
            esac
          else
            task=$(window_to_task "$w" "$STATE")
            if [ -e "$pf" ] || status_file_has_declared_wait "$STATE/$task.status"; then
              case "$(pause_state_class "$w" "$task")" in
                paused)  handle_paused_stale "$w" "$task" "$h" ;;
                working) clear_pause_state "$key"
                         printf '%s' "$h" > "$sf"
                         wedge_timer_check "$w" "$ssf" "non-terminal stale (provably working after a declared pause)" "$ewf" "$task" "$h" "$dialog" "$agent_state"
                         triage_log "absorbed non-terminal stale (provably working): $w" ;;
                *)       handle_paused_stale "$w" "$task" "$h" ;;
              esac
            else
              wedge_timer_check "$w" "$ssf" "non-terminal stale" "$ewf" "$task" "$h" "$dialog" "$agent_state"
            fi
          fi
        fi
      else
        # Pane busy or not yet stably stale: reset pending escalation bookkeeping,
        # unless a genuinely busy pane has gone too long with no completed turn -
        # then route it through busy_turn_bound_check, which hands the crossed
        # bound to the same wedge timer unless the crew declared the wait itself.
        # A pane that leaves the stale path ends the wedge episode it was in, so
        # the cap that episode fired goes with the rest of its bookkeeping.
        paused_bound=1
        if [ "$busy_now" -eq 0 ] && busy_turn_over_age "$task"; then
          busy_turn_bound_check "$w" "$task" "$h" "$ssf" "$ewf" "$dialog" "$agent_state" && paused_bound=0
        else
          wedge_episode_end "$key"
          clear_write_tracking "$key"
        fi
        # A busy pane normally means real work resumed, so stale pause bookkeeping
        # is cleared - but not in the same poll the declared-pause cadence just
        # recorded it, or the re-surface throttle it depends on would be erased and
        # the pause would re-surface every poll instead of once per long cadence.
        if [ "$paused_bound" -ne 0 ] && [ -e "$pf" ] && { [ "$n" -ge 2 ] || ! status_file_has_declared_wait "$STATE/$(window_to_task "$w" "$STATE").status"; }; then
          clear_pause_tracking "$key"
        fi
      fi
    else
      printf '%s' "$h" > "$hf"
      echo 0 > "$cf"
      paused_bound=1
      if [ "$busy_now" -eq 0 ] && busy_turn_over_age "$task"; then
        busy_turn_bound_check "$w" "$task" "$h" "$ssf" "$ewf" "$dialog" "$agent_state" && paused_bound=0
      else
        wedge_episode_end "$key"
        clear_write_tracking "$key"
      fi
      task=$(window_to_task "$w" "$STATE")
      if ! afk_present && status_file_has_declared_wait "$STATE/$task.status" && [ "$busy_now" -ne 0 ]; then
        case "$(pause_state_class "$w" "$task")" in
          paused) handle_paused_stale "$w" "$task" "$h" ;;
          # Inconclusive, but the declared wait itself still stands, so only the
          # per-hash bookkeeping resets. The re-surface throttle bounds the
          # DECLARATION, not the pane hash: an idle parked pane whose display
          # ticks (a clock, a token counter) changes hash without changing what
          # is being waited on, and clearing the throttle here would hand that
          # same wait a fresh window on every tick - the first sight of each new
          # hash reaches surface_nonterminal_stale below, so the whole declared
          # wait would re-alarm far inside PAUSE_RESURFACE_SECS.
          none)   clear_stale_hash_tracking "$key" ;;
          *)      clear_pause_tracking "$key" ;;
        esac
      elif [ "$paused_bound" -ne 0 ] && [ -e "$pf" ]; then
        # Same rule as the stable-hash branch: never clear pause bookkeeping the
        # declared-pause cadence recorded on this very poll.
        clear_pause_tracking "$key"
      fi
    fi
  done < <(recorded_windows)
}

# Independent producers keep a recoverable per-home lock through wake-induced
# turnover. Their existing durable queue and action records remain authoritative.
watcher_stage_start() {  # <stage> <function> [<args>...]
  local stage=$1 slot lock stage_pid
  WATCHER_STAGE_STARTED_NOW=0
  shift
  lock="$STATE/.watch-stage-$stage.lock"
  slot="WATCHER_STAGE_PID_$stage"
  stage_pid=${!slot:-}
  if [ -n "$stage_pid" ] && kill -0 "$stage_pid" 2>/dev/null; then return 0; fi
  pause_operation_running "$lock" && return 0
  # The child inherits this function's context. These bindings are private to
  # the launch, so the parent keeps its watcher identity and beacon ownership.
  local WATCHER_STAGE_OWNER=${WATCHER_STAGE_OWNER:-${WATCHER_PID:-}} WATCHER_STAGE_NAME=$stage
  local WATCHER_PID='' started WATCHER_STAGE_FAILURE='' secondmate_publishing=0
  (
    fm_lock_try_acquire "$lock" || exit 0
    WATCHER_PHASE=$stage
    WATCHER_PART=''
    fm_diag_now_ms
    started=$FM_DIAG_MS
    trap 'watcher_stage_cleanup "$started"' EXIT
    "$@"
  ) </dev/null >/dev/null 2>/dev/null &
  printf -v "$slot" '%s' "$!"
  WATCHER_STAGE_STARTED_NOW=1
}

watcher_stage_owner_current() {
  local owner
  { IFS= read -r owner < "$WATCH_LOCK/pid"; } 2>/dev/null && [ "$owner" = "$WATCHER_STAGE_OWNER" ]
}

watcher_stage_cleanup() {
  local rc=$? started=$1 elapsed
  pr_poll_publish_release || rc=1
  pr_poll_control_release || rc=1
  fm_active_check_stop || rc=1
  fm_check_output_cleanup
  fm_capture_output_cleanup
  fm_custom_check_snapshot_cleanup
  if [ "$WATCHER_STAGE_NAME" = checks ]; then
    rm -f -- "$STATE/.watch-check-publishing" || rc=1
  elif [ "$WATCHER_STAGE_NAME" = secondmates ] && [ -e "$STATE/.watch-secondmate-publishing" ]; then
    rm -f -- "$STATE/.watch-secondmate-publishing" || rc=1
  fi
  fm_diag_now_ms
  elapsed=$((FM_DIAG_MS - started))
  if [ "$elapsed" -ge 1000 ] || [ "$rc" -ne 0 ]; then
    fm_diag_emit operation.stage operation=watcher-stage stage="$WATCHER_STAGE_NAME" \
      run="$WATCHER_STAGE_OWNER" ms="$elapsed" rc="$rc"
  fi
  if [ "$rc" -ne 0 ] && watcher_stage_owner_current; then
    watcher_write_memo "$STATE/.watch-stage-$WATCHER_STAGE_NAME.failed" \
      "$WATCHER_STAGE_OWNER${WATCHER_STAGE_FAILURE:+$'\t'$WATCHER_STAGE_FAILURE}"
  fi
  fm_lock_release "$STATE/.watch-stage-$WATCHER_STAGE_NAME.lock"
}

# This is a delivery hint tied to an existing queue row. Revalidate the
# row in the foreground before using the producer's specific wake reason.
watcher_stage_offer() {
  local reason=$1 key=${2:-} payload row
  [ -s "$FM_WAKE_QUEUE" ] || return 0
  payload=$(printf '%s' "${3:-$reason}" | fm_wake_clean_field) || return 1
  row=$(FM_STAGE_KEY="$key" FM_STAGE_PAYLOAD="$payload" awk -F '\t' '
    (ENVIRON["FM_STAGE_KEY"] != "" ? ($3 == "check" && $4 == ENVIRON["FM_STAGE_KEY"]) : ($5 == ENVIRON["FM_STAGE_PAYLOAD"])) {
      row=$1 "-" $2
    }
    END { print row }
  ' "$FM_WAKE_QUEUE") || return 1
  fm_primary_wake_row_valid "$row" || return 0
  fm_primary_wake_record "$STATE/.watch-stage-$WATCHER_STAGE_NAME-$row.wake" "$reason" || return 1
  if main_has_eligible_queued_row exact "$row"; then exit 0; fi
}

watcher_stage_results() {
  local file row reason owner failure mate
  for file in "$STATE"/.watch-stage-secondmates-*.error; do
    [ -f "$file" ] && [ ! -L "$file" ] || continue
    IFS=$'\t' read -r owner failure < "$file" || owner=''
    rm -f -- "$file" || return 1
    [ "$owner" = "$WATCHER_PID" ] || continue
    mate=${file##*/.watch-stage-secondmates-}
    mate=${mate%.error}
    case "$mate" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
    case "$failure" in
      "relaunch ledger is unreadable"|"check wake row could not be queued")
        echo "watcher: secondmate $mate liveness: $failure" >&2 ;;
    esac
  done
  for file in "$STATE"/.watch-stage-*.failed; do
    [ -f "$file" ] || continue
    IFS=$'\t' read -r owner failure < "$file" || owner=''
    rm -f -- "$file" || return 1
    if [ "$owner" = "$WATCHER_PID" ]; then
      # Producer stderr is private. Report only recognized causes from this
      # owner's receipt, retaining the generic diagnostic for older records.
      case "${file##*/}:$failure" in
        .watch-stage-secondmates.failed:wake-loop) echo "watcher: secondmate wake-loop observation failed" >&2 ;;
        .watch-stage-secondmates.failed:liveness) echo "watcher: secondmate liveness check failed" >&2 ;;
        *) echo "watcher: ${file##*/.watch-stage-} producer failed" >&2 ;;
      esac
      return 1
    fi
  done
  for file in "$STATE"/.watch-stage-*.wake; do
    [ -f "$file" ] || continue
    row=${file%.wake}
    row=${row#"$STATE/.watch-stage-"}
    if [[ "$row" = secondmates-* ]] && secondmate_publishing_now; then continue; fi
    if [[ "$row" = checks-* ]] && [ -s "$STATE/.watch-check-publishing" ] &&
      pause_operation_running "$STATE/.watch-stage-checks.lock"; then
      continue
    fi
    row=${row#*-}
    reason=$(cat "$file") || reason=''
    rm -f -- "$file" || return 1
    if [ -n "$reason" ] && main_has_eligible_queued_row exact "$row"; then
      wake "$reason"
    fi
  done
}

watcher_obligations() {
  local -a dependency_remote_waits=()
  local obligation_batch_reason='' deadline_scan
  watcher_phase_part task-waits
  task_waits_tick || exit 1
  if [ -n "${dependency_remote_waits[0]:-}" ] &&
    [ "$(age_of "$STATE/.watch-dependency-remote")" -ge 15 ]; then
    touch "$STATE/.watch-dependency-remote"
    watcher_stage_start dependencies fm_dependency_remote_tick "${dependency_remote_waits[@]}"
  fi

  # An unrelated wake can end every poll before the ordinary check sweep.
  # Reconcile deadlines before that delivery and keep the worker scan's own
  # checkpoint, so repeated re-arms do not redo an already completed scan.
  deadline_scan="$STATE/.worker-obligations-scan"
  [ -f "$deadline_scan" ] || deadline_scan="$STATE/.last-check"
  if [ "$(age_of "$deadline_scan")" -ge "$CHECK_INTERVAL" ]; then
    watcher_phase_part obligation-status
    obligation_status_tick || exit 1
    touch "$STATE/.worker-obligations-scan"
  fi
  watcher_phase_part primary-actions
  primary_action_tick || exit 1
  watcher_phase_part ''
  [ -z "$obligation_batch_reason" ] || wake "$obligation_batch_reason"
}

watcher_inactive_reconcile() {
  # The existing poll loop also owns the bounded inactive-outcome cadence.
  # This is mechanical and silent unless a durable terminal-outcome obligation
  # was created, so quiet cycles never wake firstmate or consume model tokens.
  local inactive_out=
  if inactive_out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$SCRIPT_DIR/fm-inactive-reconcile.sh" scan 2>/dev/null); then
    inactive_out=${inactive_out%%$'\n'*}
    case "$inactive_out" in
      'actionable: '*) watcher_stage_offer "check: inactive-outcome" '' "${inactive_out#actionable: }" ;;
    esac
  else
    triage_log "inactive-outcome reconciliation unavailable"
  fi
}

watcher_secondmates() {
  # Parent-owned secondmate pending-reply reconciliation: resolve correlated
  # parent reports, observe backend busy/idle turn completion, send one recovery
  # repost after grace, and escalate once if the recovery turn is also missed.
  # No conversation scraping; unresolved records are never silently expired.
  fm_pending_reply_tick "$STATE" || true

  # Endpoint liveness runs before queue observation: a positively dead or
  # missing secondmate endpoint is relaunched here on a bounded cadence, which
  # is also what unsticks that mate's foreign wake queue. The tick's single
  # wake exits the cycle like every other wake, so its marker is stamped before
  # any relaunch and the restarted watcher will not re-probe early.
  secondmate_liveness_tick || {
    WATCHER_STAGE_FAILURE=liveness
    exit 1
  }

  # A live secondmate endpoint does not prove that its own wake loop is alive.
  # Observe the foreign queue before the rest of this cycle so an aged row wakes
  # the parent without consuming or rewriting the receiving home's record.
  secondmate_wake_stall_tick || {
    WATCHER_STAGE_FAILURE=wake-loop
    exit 1
  }
}

watcher_process_event_scan() {
  watcher_events_mark
  # Publication without registration is invisible to the generic runner.
  # Discover only this home's boards, including those whose worker has gone,
  # restore missing registrations and wake for missing coverage without acknowledging feedback.
  if ! FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-lavish-watch.sh" scan >/dev/null 2>&1; then
    if [ "$(age_of "$STATE/.lavish-watch-error")" -ge 300 ]; then
      if watch_event_append check "procevent:lavish-watch:unattended:unavailable-$(date +%s)-$RANDOM" \
        "check: unattended Lavish board coverage unavailable; run bin/fm-lavish-watch.sh scan to inspect the failure"; then
        touch "$STATE/.lavish-watch-error"
      fi
    fi
  else
    rm -f -- "$STATE/.lavish-watch-error"
  fi
  # Process-to-event liveness repair. This never discovers a result by polling:
  # each registered source has its own child blocking on that source, and this
  # only republishes results already captured durably and restarts a source
  # whose owner is gone. It is a no-op with nothing registered.
  if [ -d "$STATE/procevent" ]; then
    # A reconcile that times out under load is recoverable and the next cycle
    # retries it, so only the third consecutive failure wakes firstmate, once;
    # any success clears the count.
    if ! FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-procevent.sh" reconcile >/dev/null 2>&1; then
      reconcile_failures=$(cat "$STATE/.procevent-reconcile-failures" 2>/dev/null)
      case "$reconcile_failures" in ''|*[!0-9]*) reconcile_failures=0 ;; esac
      reconcile_failures=$((reconcile_failures + 1))
      printf '%s\n' "$reconcile_failures" > "$STATE/.procevent-reconcile-failures" 2>/dev/null || true
      if [ "$reconcile_failures" -eq 3 ]; then
        watch_event_append check "procevent:reconcile:unattended:failed-$(date +%s)-$$" \
          "check: process-event coverage unavailable: reconciliation failed or exceeded its deadline on 3 consecutive cycles; the next cycle retries. Run bin/fm-procevent.sh reconcile to inspect the failure." || true
      fi
    else
      rm -f -- "$STATE/.procevent-reconcile-failures"
    fi
  fi
}

watcher_checks() {
  # Finish identity-bound merge retirements before their fixed paths can run.
  if ! fm_pr_poll_retirement_recover_all "$STATE" "$SCRIPT_DIR/fm-pr-poll.sh"; then
    local reason="check: rejected unauthenticated PR poll retirement receipts:$FM_PR_POLL_RETIREMENT_REJECTED"
    fm_primary_wake_record "$STATE/.watch-check-publishing" pr-poll-retirement || return 1
    watch_event_append check pr-poll-retirement "$reason" || return 1
    touch "$STATE/.last-check"
    wake "$reason"
    return 0
  fi
  if [ "$(age_of "$STATE/.last-check")" -ge "$CHECK_INTERVAL" ]; then
    # Usage is eventual reporting. An expensive transcript read must not hold
    # the beacon or delay classification of worker signals.
    for usage_meta in "$STATE"/*.meta; do
      [ -f "$usage_meta" ] || continue
      fm_run_timed 120 "$WATCH_PATH" --refresh-usage </dev/null >/dev/null 2>&1 &
      break
    done
    # Progress obligations use the slow mechanical cadence and are carried with
    # the next captain-relevant status wake, without creating a separate turn.
    local progress_obligations rejected_checks contribution_check_output
    progress_obligations=$(FM_HOME="$FM_HOME" FM_SIGNAL_GRACE="$SIGNAL_GRACE" \
      "$SCRIPT_DIR/fm-tasks-axi.sh" progress-check 2>/dev/null) || progress_obligations=
    if [ "$progress_obligations" != "$(cat "$STATE/.progress-reconciliation" 2>/dev/null || true)" ]; then
      printf '%s' "$progress_obligations" > "$STATE/.progress-reconciliation" || exit 1
    fi
    rejected_checks=
    contribution_check_output=
    for c in "$STATE"/*.check.sh; do
      [ -e "$c" ] || continue
      # Finish the current check across a wake, then let its successor
      # take the next one.
      watcher_stage_owner_current || return 0
      is_pr_poll=0
      if [ "$(basename "$c")" = x-watch.check.sh ]; then
        if fmx_poll_shim_valid "$c" "$FM_HOME" "$FM_ROOT" \
          && [ -f "$FM_ROOT/bin/fm-x-poll.sh" ] && [ ! -L "$FM_ROOT/bin/fm-x-poll.sh" ]; then
          FM_HOME="$FM_HOME" run_check_capture "$FM_ROOT/bin/fm-x-poll.sh" || exit 1
          out=$FM_CHECK_RESULT
        else
          rejected_checks="$rejected_checks $c"
          continue
        fi
      else
        id=$(basename "$c" .check.sh)
        if fm_pr_poll_snapshot_capture "$STATE" "$id" "$SCRIPT_DIR/fm-pr-poll.sh" \
          || { rerecord_device_shifted_pr_poll "$id" \
            && fm_pr_poll_snapshot_capture "$STATE" "$id" "$SCRIPT_DIR/fm-pr-poll.sh"; }; then
          is_pr_poll=1
          provider=$FM_PR_POLL_SNAPSHOT_PROVIDER
          url=$FM_PR_POLL_SNAPSHOT_URL
          host=$FM_PR_POLL_SNAPSHOT_HOST
          path=$FM_PR_POLL_SNAPSHOT_PATH
          number=$FM_PR_POLL_SNAPSHOT_NUMBER
          PR_POLL_CONTROL_LOCK="$STATE/.control-$id.lock"
          fm_lock_acquire_wait "$PR_POLL_CONTROL_LOCK" || exit 1
          if ! fm_pr_poll_snapshot_matches "$STATE" "$id" "$SCRIPT_DIR/fm-pr-poll.sh"; then
            pr_poll_control_release || exit 1
            triage_log "PR poll for $id changed before its validated check; skipping the stale snapshot"
            continue
          fi
          run_check_capture "$SCRIPT_DIR/fm-pr-poll.sh" --validated \
            "$provider" "$url" "$host" "$path" "$number" || exit 1
          out=$FM_CHECK_RESULT
        elif fm_custom_check_snapshot_prepare "$STATE" "$id"; then
          # shellcheck disable=SC2031 # The successful prepare above sets this in the checking shell.
          custom_snapshot=$FM_CUSTOM_CHECK_SNAPSHOT
          run_check_capture "$custom_snapshot" || exit 1
          out=$FM_CHECK_RESULT
          fm_custom_check_snapshot_cleanup
        else
          fm_custom_check_snapshot_cleanup
          rejected_checks="$rejected_checks $c"
          continue
        fi
      fi
      if [ -n "$out" ]; then
        if [ "$(basename "$c")" = contributions.check.sh ]; then
          contribution_check_output=
          contribution_check_diagnostics=
          while IFS= read -r contribution_check_line; do
            case "$contribution_check_line" in
              'contribution-wake: check: contributions '*)
                contribution_check_output="${contribution_check_output}${contribution_check_line#contribution-wake: }"$'\n'
                ;;
              *) contribution_check_diagnostics="${contribution_check_diagnostics}${contribution_check_line}"$'\n' ;;
            esac
          done <<EOF
$out
EOF
          if [ -n "$contribution_check_diagnostics" ]; then
            out=${contribution_check_diagnostics%$'\n'}
          elif [ -n "$contribution_check_output" ]; then
            continue
          fi
        fi
        reason="check: $c: $out"
        if [ "$is_pr_poll" -eq 1 ] && [ "$out" = merged ]; then
          if [ "$(fm_meta_get "$STATE/$id.meta" kind)" = secondmate ]; then
            # A merge poll armed on a secondmate is residue: the mate is a
            # persistent worker, never landed work, and the merge it detected
            # belongs to a task in the mate's own home. Retire the poll with no
            # outcome and no wake; bin/fm-pr-check.sh refuses to arm another.
            retire_merged_pr_poll "$id"
            pr_poll_control_release || exit 1
            touch "$STATE/.last-check"
            triage_log "retired a merge poll armed on secondmate $id without reporting an outcome"
            continue
          fi
          if ! fm_merge_authority_read "$STATE" "$id" \
              "$provider" "$host" "$path" "$number"; then
            triage_log "no matching persisted merge authority for $id; recording an external merge outcome"
          fi
          merge_authority=$FM_MERGE_AUTHORITY
          merge_authority_record_identity=$FM_MERGE_AUTHORITY_RECORD_IDENTITY
          merge_outcome_rc=0
          fm_primary_wake_record "$STATE/.watch-check-publishing" "merged-$id-$url" || exit 1
          fm_merge_outcome_report "$FM_HOME" "$STATE" "$id" "$url" poll \
            "$merge_authority" || merge_outcome_rc=$?
          if [ "$merge_outcome_rc" -ne 0 ]; then
            triage_log "merge outcome for $id could not be recorded (rc=$merge_outcome_rc)"
            exit 1
          fi
          if [ -n "$merge_authority_record_identity" ] \
            && ! fm_merge_authority_remove_if_matches "$STATE" "$id" \
              "$provider" "$host" "$path" "$number" "$merge_authority" \
              "$merge_authority_record_identity"; then
            triage_log "published merge outcome for $id but could not retire its authority record"
            exit 1
          fi
          retire_merged_pr_poll "$id"
          pr_poll_control_release || exit 1
          touch "$STATE/.last-check"
          if [ "$FM_MERGE_OUTCOME_ALREADY_RECORDED" = true ]; then
            rm -f -- "$STATE/.watch-check-publishing" || exit 1
            triage_log "absorbed duplicate merged PR poll result for $id"
            continue
          fi
          wake "$reason" "merged-$id-$url"
        fi
        pr_poll_control_release || exit 1
        fm_primary_wake_record "$STATE/.watch-check-publishing" "$c" || exit 1
        watch_event_append check "$c" "$reason" || exit 1
        touch "$STATE/.last-check"
        wake "$reason"
      fi
      pr_poll_control_release || exit 1
    done
    if [ -n "$rejected_checks" ]; then
      reason="check: rejected unauthenticated state checks:$rejected_checks"
      fm_primary_wake_record "$STATE/.watch-check-publishing" unauthenticated-state-checks || exit 1
      watch_event_append check unauthenticated-state-checks "$reason" || exit 1
      touch "$STATE/.last-check"
      wake "$reason"
    fi
    touch "$STATE/.last-check"
    if [ -n "$contribution_check_output" ]; then
      wake "${contribution_check_output%%$'\n'*}"
    fi
  fi
}

watcher_ready_observer() {
  # Revalidate the backlog in its own stage, even when a notice ends the
  # foreground poll. The fingerprint can involve an external backlog adapter.
  [ "$WATCH_BACKLOG_PROBED" = 1 ] || watcher_backlog_probe
  if watcher_ready_backlog_changed || [ "$(age_of "$STATE/.ready-observed")" -ge 300 ]; then
    ready_obligations_tick poll
  fi
}

watcher_start_producers() {
  if watcher_ready_backlog_changed; then
    watcher_stage_start ready ready_obligations_tick
  fi
  if watcher_inactive_due; then
    watcher_stage_start inactive watcher_inactive_reconcile
  fi
  if [ "$WATCHER_COMPLETE_POLLS" -eq 0 ] || [ "$(age_of "$STATE/.last-check")" -ge "$CHECK_INTERVAL" ]; then
    watcher_stage_start checks watcher_checks
  fi
  if [ -s "${FM_DATA_OVERRIDE:-$FM_HOME/data}/secondmates.md" ] ||
    compgen -G "$STATE/*.meta" >/dev/null; then
    watcher_stage_start secondmates watcher_secondmates
  fi
  if [ -r "$STATE/.primary-turn" ]; then
    watcher_stage_start primary watcher_primary_delivery
  fi
  if watcher_events_due; then
    watcher_stage_start events watcher_process_event_scan
  fi
}

watcher_primary_delivery() {
  fm_primary_active_turn_tick
  fm_primary_wake_tick
}

watcher_panes() {
  local observer
  pane_observation_pass
  login_expiry_tick || return 1
  fm_current_pid observer || return 1
  fm_primary_wake_record "$STATE/.pane-observed" "$WATCHER_STAGE_OWNER:$observer"
}

watcher_maintenance() {
  cleanup_tick || return 1
  worktree_archive_tick || return 1
  # Opt-in observers have their own durable inputs and can finish across wakes.
  ! watcher_fleet_capture_due || FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG "$SCRIPT_DIR/fm-fleet-ledger.sh" capture --poll || true
  [ ! -e "$CONFIG/herdr-project-groups" ] || FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG "$SCRIPT_DIR/fm-herdr-groups.sh" sync || true
}

while :; do
  fm_diag_now_ms
  poll_started=$FM_DIAG_MS
  watcher_require_owner
  touch "$BEAT"
  # Bootstrap starts control at upgrade. The watcher can recover it even
  # when all remaining holders predate that upgrade.
  if [ "${FM_USAGE_PROFILE:-}" != off ] && [ ! -e "$FM_HOME/.fm-lab-home" ] &&
    [ ! -L "$FM_HOME/.fm-lab-home" ]; then
    governor_units=${FM_GOVERNOR_DIR:-${FM_TEST_LOCK_DIR:-/tmp}/firstmate-governor-$UID}/units
    for governor_unit in "$governor_units"/{test,lint,lab,job}-*.json; do
      [ -f "$governor_unit" ] || continue
      env FM_HOME="$FM_HOME" FM_CONFIG_OVERRIDE="$CONFIG" \
        python3 -B "$SCRIPT_DIR/fm-governor-controller.py" ||
        triage_log "resource governor controller check failed; the next poll will retry"
      break
    done
  fi
  # A wake can end the poll and cleanup can fail. Give existing task jobs
  # their ordinary dispatch pass under this owner before either can cut it short.
  for job_directory in "$STATE"/*.jobs; do
    [ -d "$job_directory" ] || continue
    watcher_phase_part task-jobs
    python3 "$SCRIPT_DIR/fm-task-job.py" --dispatch "$STATE" ||
      triage_log "task job dispatch failed; the next poll will retry pending jobs"
    watcher_phase_part ''
    break
  done
  # Worker Stop publishes the safe point; lifecycle control must run outside
  # the retiring worker's process scope (which reaps all of its descendants).
  # Placed after the worker signals, it never ran while a queued reminder ended
  # each cycle at its priority queue: on 10 Dec five ready relays waited up to
  # 75 minutes, their workers idle and unclosable.
  watcher_phase_part relay-dispatch
  python3 "$SCRIPT_DIR/fm-worker-relay.py" --dispatch "$FM_HOME" "$STATE"
  watcher_phase_part ''
  # A stream of unrelated wakes can exit before the declared-wait scan.
  owned_wait_poll || triage_log 'owned wait page unavailable'
  # A finished worker closes only after its relay result is read, so the
  # results come before anything that can end the poll, like the dispatch.
  watch_relay_results || exit 1
  FM_HEARTBEAT_ACTIONABLE=0
  PAUSE_HOLD_SCAN=; PAUSE_HOLD_IDS=
  # Start overdue independent observers without waiting for their scans. A
  # steady stream of notices can end each cycle before its ordinary phases.
  watcher_stage_start obligations watcher_obligations
  [ -e "$STATE/.ready-observed" ] || touch "$STATE/.ready-observed"
  watcher_poll_phase worker-completion
  worker_completion_start
  PANE_OBSERVED_FIRST=0
  if [ ! -e "$STATE/.pane-observed" ]; then
    touch "$STATE/.pane-observed"
  elif [ "$(age_of "$STATE/.pane-observed")" -ge 300 ]; then
    PANE_OBSERVED_FIRST=1
    watcher_stage_start panes watcher_panes
  fi
  home_summary_refresh_tick
  # A delivery check is due independently of capacity to start another worker.
  # Reuse the budget sampler and let its actionable result go first at return.
  if [ "${FM_BUDGETS:-1}" != 0 ] \
    && [ "$(age_of "$STATE/.budgets-tick")" -ge "${FM_DIAG_SAMPLE_SECS:-300}" ]; then
    touch "$STATE/.budgets-tick" 2>/dev/null || true
    FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG \
      python3 "$SCRIPT_DIR/fm-budgets.py" check </dev/null >/dev/null 2>&1 &
  fi
  if [ -s "$FM_WAKE_QUEUE" ]; then
    watcher_ready_after_check || triage_log "ready work could not be checked between queue reminders"
    watcher_stage_start ready watcher_ready_observer
    resurface_after_downtime priority
  fi
  watcher_backlog_probe
  watcher_start_producers
  watcher_poll_phase declared-waits
  collect_pause_wakes || exit 1

  watcher_poll_phase worker-signals
  # The phase holds several scanners; time each so a slow one is named.
  watcher_phase_part test-run-progress
  test_run_stall_tick || triage_log "test run progress probe unavailable"
  watcher_phase_part priority-queue
  watcher_surface_priority_queue status
  watcher_stage_results || exit 1
  watcher_surface_priority_queue
  watcher_stage_start ready ready_obligations_tick
  watcher_phase_part wait-signals
  worker_wait_signal_tick
  codex_turn_backstop_tick
  # Inspect turn-end markers before unrelated scanners can delay their wake.
  watcher_phase_part turn-ends
  process_worker_turn_ends
  watcher_phase_part ''

  watcher_phase_part cleanup
  if watcher_fleet_capture_due || [ -e "$CONFIG/herdr-project-groups" ] ||
    [ "$(age_of "$STATE/.cleanup-probed")" -ge 60 ]; then
    watcher_stage_start maintenance watcher_maintenance
  fi

  operational_alarm="$STATE/budget-operational-progress.budget-alarm"
  if [ -f "$operational_alarm" ]; then
    reason=$(cat "$operational_alarm" 2>/dev/null) || reason=
    if [ -n "$reason" ] && ! fm_wake_pause_held check budget:operational-progress "$reason"; then
      append_rc=0
      watch_event_append_try check budget:operational-progress "$reason" || append_rc=$?
      case "$append_rc" in
        0) rm -f -- "$operational_alarm"; wake "$reason" ;;
        75) ;;
        *) exit 1 ;;
      esac
    fi
  fi
  watcher_phase_part ''
  watcher_poll_phase fleet-observation
  # Daily reminder of what waits for the captain (bin/fm-captain-notice.py):
  # once per local day from FM_CAPTAIN_REMINDER_HOUR, only with a notification
  # command configured. The day is recorded before the detached run starts.
  if [ -f "${FM_NOTIFICATION_COMMAND_FILE:-$CONFIG/notification-command.json}" ] \
    && [ "$(cat "$STATE/.captain-reminder-day" 2>/dev/null)" != "$(date +%Y-%m-%d)" ] \
    && [ "$((10#$(date +%H)))" -ge "${FM_CAPTAIN_REMINDER_HOUR:-9}" ]; then
    date +%Y-%m-%d > "$STATE/.captain-reminder-day" 2>/dev/null || true
    python3 "$SCRIPT_DIR/fm-captain-notice.py" --home "$FM_HOME" --kind reminder </dev/null >/dev/null 2>&1 &
  fi
  if watcher_has_lane_policy &&
    [ "$(age_of "$STATE/lane-capacity.json")" -ge "$LANE_CAPACITY_PUBLISH_INTERVAL" ]; then
    lane_capacity_publish_detached
  fi

  # Diagnostic log (bin/fm-diag.sh): each worker's processes and unreaped
  # zombies, sampled in the background on a fixed cadence.
  if [ "${FM_DIAGNOSTICS:-1}" != 0 ] \
    && [ "$(age_of "$STATE/.diag-worker-sample")" -ge "${FM_DIAG_SAMPLE_SECS:-300}" ]; then
    touch "$STATE/.diag-worker-sample" 2>/dev/null || true
    python3 "$SCRIPT_DIR/fm-worker-processes.py" sample "$STATE" </dev/null >/dev/null 2>&1 &
  fi

  for budget_alarm in "$STATE"/*.budget-alarm; do
    [ -f "$budget_alarm" ] || continue
    [ "$budget_alarm" != "$operational_alarm" ] || continue
    reason=$(cat "$budget_alarm")
    budget_key=${budget_alarm##*/budget-}
    append_rc=0
    watch_event_append_try check "budget:${budget_key%.budget-alarm}" "$reason" || append_rc=$?
    [ "$append_rc" -ne 75 ] || continue
    [ "$append_rc" -eq 0 ] || exit 1
    rm -f -- "$budget_alarm"
    wake "$reason"
  done

  # Bearings publishes reconcile asks as local one-shot request files and
  # returns before any mate delivery. Supervision owns their later delivery;
  # a skipped or failed request remains durable for another poll.
  if reconcile_requests_pending; then
    reconcile_requests_detached
  fi

  watcher_poll_phase process-events
  # Then deliver any queued-but-unsurfaced result, including one a runner
  # published while this watcher was between cycles.
  procevent_surface_queued

  watcher_poll_phase signal-delivery
  watcher_stage_results || exit 1
  process_signals

  # Pending results and status events carry their own durable wake. Fall back
  # to the generic downtime reason only after those owners have classified them.
  resurface_after_downtime

  if [ "$PANE_OBSERVED_FIRST" = 0 ]; then
    watcher_poll_phase pane-observation
    watcher_stage_start panes watcher_panes
  fi

  watcher_poll_phase fleet-heartbeat
  # Heartbeat: the watcher runs a cheap fleet-scan at a regular cadence no matter
  # what. Time-based via .last-heartbeat mtime; interval doubles per consecutive
  # no-change heartbeat (idle fleet) up to HEARTBEAT_MAX, and resets on any
  # surfaced non-heartbeat wake.
  streak=$(cat "$STATE/.heartbeat-streak" 2>/dev/null || echo 0)
  [ "$streak" -gt 12 ] && streak=12
  hb=$(( HEARTBEAT * (1 << streak) ))
  [ "$hb" -gt "$HEARTBEAT_MAX" ] && hb=$HEARTBEAT_MAX
  if [ "$(age_of "$STATE/.last-heartbeat")" -ge "$hb" ]; then
    # Triage: in always-on mode a heartbeat is benign unless the cheap fleet-scan
    # turns up a captain-relevant status the per-wake path missed. Absorb the
    # no-change case (advance the schedule and back off exactly as wake() would,
    # without exiting), including while the away-mode daemon owns the queue.
    if heartbeat_scan_finds_actionable; then
      FM_HEARTBEAT_ACTIONABLE=1
      # Backstop: a captain-relevant event the per-wake path absorbed by mistake.
      # Delivery commits only its captured snapshots after successful output;
      # actionable results and open questions are delivered immediately.
      append_rc=0
      watch_event_append_try heartbeat heartbeat heartbeat || append_rc=$?
      case "$append_rc" in
        0) touch "$STATE/.last-heartbeat"; wake "heartbeat" ;;
        75) ;;
        *) exit 1 ;;
      esac
    else
      if ! mark_all_captain_relevant_surfaced; then
        append_rc=0
        watch_event_append_try heartbeat heartbeat heartbeat || append_rc=$?
        case "$append_rc" in
          0) touch "$STATE/.last-heartbeat"; wake "heartbeat" ;;
          75) ;;
          *) exit 1 ;;
        esac
      fi
      touch "$STATE/.last-heartbeat"
      echo $(( $(cat "$STATE/.heartbeat-streak" 2>/dev/null || echo 0) + 1 )) > "$STATE/.heartbeat-streak"
      watch_info_record heartbeat "no captain-relevant change"
    fi
  fi

  watch_info_summary_tick

  # Terminal wait: a bounded native-event wait for push-capable homes (herdr),
  # else the blind poll sleep. See event_wait_or_sleep.
  watcher_poll_phase wait
  watcher_require_owner
  fm_diag_now_ms
  fm_diag_emit operation.stage operation=watcher-round stage=complete run="$WATCHER_PID" \
    ms="$((FM_DIAG_MS - poll_started))" rc=0
  WATCHER_COMPLETE_POLLS=$((WATCHER_COMPLETE_POLLS + 1))
  printf '%s:%s\n' "$WATCHER_PID" "$WATCHER_COMPLETE_POLLS" > "$BEAT"
  poll_wait=$POLL
  case "$poll_wait" in
    ''|*[!0-9]*) ;; # Fractional polls already revisit a grace deadline sooner.
    *) for grace_due in "${SIGNAL_GRACE_DUE_AT:-0}" "${TURN_GRACE_DUE_AT:-0}"; do
         [ "$grace_due" -gt 0 ] || continue
         grace_left=$((grace_due - SECONDS))
         [ "$grace_left" -gt 0 ] || grace_left=1
         [ "$grace_left" -ge "$poll_wait" ] || poll_wait=$grace_left
       done ;;
  esac
  event_wait_or_sleep "$poll_wait"
  WATCHER_PHASE=
done
