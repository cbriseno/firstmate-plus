#!/usr/bin/env bash
# shellcheck source=bin/fm-hook-checkout-lib.sh # A conflicted task checkout stands down first.
. "${BASH_SOURCE[0]%/*}/fm-hook-checkout-lib.sh" 2>/dev/null && fm_hook_conflicted_task_checkout && exit 0
# Turn-end guard for any firstmate PRIMARY session: the main home OR a
# secondmate's own home. A secondmate runs its own primary firstmate session and
# is guarded exactly like the main primary; only child crew/scout worktrees are
# exempt (see the scoping block below and docs/turnend-guard.md).
#
# fm-guard.sh (bin/fm-guard.sh) is pull-based: it only warns when some other
# supervision script happens to run. A primary session that ends a turn without
# resuming its harness supervision protocol, and then never runs another
# fleet-touching command itself, can sit blind for hours.
# This script is push-based: verified harness turn-end hooks invoke it every time
# the primary is about to end a turn.
# Claude and codex can block directly by preserving exit status 2 and stderr.
# OpenCode and pi adapters use the same predicate and force one bounded
# follow-up because their turn-end events are passive. Grok delegates native
# blocking when its running Stop payload advertises that capability, with one
# bounded resume fallback for payloads from pre-native processes. Cursor calls
# this guard back with --cursor from bin/fm-turnend-guard-cursor.sh and renders
# exit 2 as one bounded follow-up, because exit 2 is a silent no-op on Cursor's
# stop step; without that flag a Cursor-shaped payload is the Claude-settings
# duplicate Cursor also loads, and this guard stands down.
# See docs/turnend-guard.md for the per-harness mechanics, validation evidence,
# and fail-open tradeoffs.
#
# Ships with TRACKED harness hook files at the repo root, so this file is
# checked out into every worktree of this repo: the primary checkout, every
# secondmate home (treehouse-leased or git-cloned), and any crewmate/scout task
# worktree spawned to work on firstmate itself (the recursive "firstmate
# improving itself" case). A secondmate home runs its OWN primary firstmate
# session, so it must be guarded like the main primary; only child crew/scout
# worktrees are exempt. It must therefore scope itself at runtime to a real
# primary checkout - the main home or a genuinely marked secondmate home - and
# stay a silent, fast no-op inside child task worktrees.
#
# Away mode (state/.afk): the away-mode daemon owns supervision and runs the
# watcher one-shot, restarting it after every wake, so the watch lock is
# regularly unheld at a turn boundary with nothing wrong. A live
# identity-matched daemon holding this home, plus a fresh beacon, is what
# proves supervision there - see fm_afk_daemon_owns_supervision in
# bin/fm-wake-lib.sh. The beacon freshness test there uses AFK_GRACE
# (fm_poll_derived_grace, docs/turnend-guard.md "Guard grace and the poll
# cadence"), not the flat $GRACE every other check on this page uses: the
# daemon starts a fresh one-shot watcher only after it finishes handling the
# previous wake, and that handling can legitimately run past a flat 300s
# window under load (a slow registered check, a busy supervisor pane) with the
# daemon perfectly healthy throughout. The strict watcher predicate and $GRACE
# are unchanged everywhere else, including for a dead daemon pid or a beacon
# older than AFK_GRACE, which still block.
#
# Loop-guard, codex/Grok (default) mode: never block twice in the same turn.
# Codex uses stop_hook_active and Grok uses stopHookActive; typed camel-case
# takes precedence when both spellings are present. A true value means the
# current stop attempt already follows a block, so the default guard allows it.
# The explicit Codex native root delegates before this legacy loop allowance;
# its Stop owner owns the required handoff check even after a previous block.
# Passive harness adapters provide their own one-follow-up guard before calling
# this script.
# That bounds those harnesses to at most one forced continuation per turn -
# never a wedged, un-endable session - while still nagging again on a later turn
# if the problem persists.
#
# Loop-guard, --claude mode (Stop-owned auto-arm cooperation): Claude Code
# marks EVERY stop after ANY stop-hook-driven continuation stop_hook_active=true,
# including turns started by the asyncRewake auto-arm, so the one-shot allow
# would re-open the exact blind window this guard exists to close
# (docs/turnend-guard.md records the 2026-07-21 incident). In --claude mode this
# guard ignores stop_hook_active and instead cooperates with the Stop-owned
# auto-arm (bin/fm-claude-stop-autoarm.sh), which fires on the same Stop event:
#   1. a live identity-matched watcher with a fresh beacon - or, in away mode, a
#      live identity-matched daemon with a fresh beacon - allows immediately;
#   2. an unhealthy session with a verified live session-lock owner it does not
#      own under the shared ancestry-or-trusted-id verdict exits with a read-only
#      diagnostic instead of blocking a session that cannot repair supervision
#      without stealing ownership;
#   3. otherwise wait briefly (FM_CLAUDE_AUTOARM_SYNC_WAIT_MS, default 30000ms)
#      for the auto-arm to claim this home (a live OPEN generation claim in the
#      state/.claude-autoarm-epoch ledger - fm_autoarm_claim_open - or a legacy
#      build's lock-holding claim under the legacy abandonment proof) or to
#      record a fresh actionable exit-2 outcome
#      (state/.claude-autoarm-epoch) for this event epoch - either proof allows
#      without consuming a continuation, so one event epoch yields exactly one recovery turn;
#      the first fresh exhausted-failure epoch preserves the bounded progression,
#      while later fresh failed epochs consume it instead of resetting it;
#   4. only when neither materializes is the auto-arm genuinely absent: re-block
#      with the repair banner, bounded to FM_CLAUDE_TURNEND_BLOCK_BUDGET
#      (default 3) consecutive blocks per session - safely below Claude Code's
#      hard 8-consecutive-block override - then allow one loud attended
#      fail-open only for an already verified failure episode. The budget
#      charges each event epoch once, and it also charges every re-block
#      against an epoch the auto-arm never advanced past the previous
#      re-block (budget_account_current_epoch owns that rule), so an inert
#      hook that leaves the ledger frozen cannot hold the guard in an
#      unbounded re-block loop below that override.
set -u
# Diagnostic log (bin/fm-diag.sh): this hook's duration and exit status; the
# EXIT trap below records it.
# shellcheck source=bin/fm-diag.sh
. "${BASH_SOURCE[0]%/*}/fm-diag.sh" 2>/dev/null && { fm_diag_hook_begin stop-guard; fm_diag_stage_begin stop-guard input; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
GRACE=${FM_GUARD_GRACE:-300}
WATCH="$SCRIPT_DIR/fm-watch.sh"
CLAUDE_MODE=0
PRIMARY_TURN_OWNER=
PRIMARY_TURN_IDENTITY=
SYNC_WAIT_MS=${FM_CLAUDE_AUTOARM_SYNC_WAIT_MS:-30000}
EPOCH_FRESH=${FM_CLAUDE_AUTOARM_EPOCH_FRESH:-15}
BLOCK_BUDGET=${FM_CLAUDE_TURNEND_BLOCK_BUDGET:-3}
case "$SYNC_WAIT_MS" in ''|*[!0-9]*) SYNC_WAIT_MS=30000 ;; esac
case "$EPOCH_FRESH" in ''|*[!0-9]*|0) EPOCH_FRESH=15 ;; esac
case "$BLOCK_BUDGET" in ''|*[!0-9]*|0) BLOCK_BUDGET=3 ;; esac

for arg in "$@"; do
  case "$arg" in
    --claude) CLAUDE_MODE=1 ;;
    *) echo "usage: $(basename "$0") [--claude]" >&2; exit 2 ;;
  esac
done

# A Claude secondmate's home carries .fm-busy-stop (bin/fm-spawn.sh), and this
# guard is then the only Stop writer of the parent home's busy record for that
# gen: every exit records the Stop's outcome, busy when exit 2 blocks it into a
# continuation and idle otherwise. Claude runs Stop hooks in parallel, so a
# second Stop writer could land after this one and flip the verdict.
# shellcheck disable=SC2329 # Invoked by the EXIT trap below.
record_parent_stop_state() {
  local status=$1 pointer="$FM_ROOT/.fm-busy-stop" key value writer='' state='' id='' gen='' verdict=idle event=stop
  [ "$CLAUDE_MODE" -eq 1 ] || return 0
  [ -f "$pointer" ] && [ ! -L "$pointer" ] || return 0
  while IFS='=' read -r key value; do
    case "$key" in
      writer) writer=$value ;;
      state) state=$value ;;
      id) id=$value ;;
      gen) gen=$value ;;
    esac
  done < "$pointer"
  [ -n "$state" ] && [ -n "$id" ] && [ -n "$gen" ] && [ -x "$writer" ] || return 0
  if [ "$status" -eq 2 ]; then
    verdict=busy
    event=stop-blocked
  fi
  "$writer" apply "$state" "$id" "$verdict" --gen "$gen" --source claude-hook --event "$event" >/dev/null 2>&1 || true
}
guard_exit() {
  local guard_status=$?
  if [ -n "$PRIMARY_TURN_IDENTITY" ] && [ "$guard_status" -eq 0 ]; then
    # shellcheck source=bin/fm-primary-wake-lib.sh
    . "$SCRIPT_DIR/fm-primary-wake-lib.sh"
    if fm_primary_turn_record_for_owner idle "$PRIMARY_TURN_OWNER" "$PRIMARY_TURN_IDENTITY" &&
      compgen -G "$STATE/relay-start.*" >/dev/null; then
      # shellcheck source=bin/fm-lock-transfer-ack-lib.sh
      . "$SCRIPT_DIR/fm-lock-transfer-ack-lib.sh"
      fm_transfer_record_stop "$STATE" "$PRIMARY_TURN_OWNER" "$PRIMARY_TURN_IDENTITY" || :
    fi
  fi
  if declare -F fm_diag_hook_end >/dev/null; then
    if [ -n "${FM_DIAG_STEP:-}" ]; then fm_diag_step stop-guard ''; fi
    fm_diag_stage_end "$guard_status"
    fm_diag_hook_end "$guard_status"
  fi
  record_parent_stop_state "$guard_status"
}
trap guard_exit EXIT

# shellcheck source=bin/fm-supervision-lib.sh
. "$SCRIPT_DIR/fm-supervision-lib.sh"
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
# shellcheck source=bin/fm-hook-host-lib.sh
. "$SCRIPT_DIR/fm-hook-host-lib.sh"

# Read the whole turn-end hook payload once; never block on unreadable/absent
# stdin.
PAYLOAD=$(cat 2>/dev/null || true)
[ -n "$PAYLOAD" ] || exit 0

# jq is the repo's established JSON dependency (bin/fm-x-poll.sh uses the same
# "missing jq -> silent no-op" degrade). Without it we cannot safely read the
# loop-guard field, so we must never block - fail open, not noisy.
command -v jq >/dev/null 2>&1 || exit 0

# A Cursor primary also loads the tracked Claude settings, and Cursor's own
# registration owns its turn boundary through bin/fm-turnend-guard-cursor.sh,
# which calls this guard back with --cursor. Without that flag a Cursor-delivered
# payload is the Claude-compatibility duplicate and must not create a second
# continuation path (docs/turnend-guard.md "Harness integrations").
if fm_hook_payload_is_foreign_host "$PAYLOAD"; then
  exit 0
fi

# Decode the common fields once. The strict value still controls the native
# loop guard, and the continuation check also honors either true spelling.
stop_fields=$(jq -r '
  if type != "object" then error("payload")
  else [
    ((.hook_event_name // .hookEventName // "Stop") == "Stop"),
    (.hook_event_name == "Stop"),
    (.stopHookActive == true or .stop_hook_active == true),
    (if has("stopHookActive") then .stopHookActive
     elif has("stop_hook_active") then .stop_hook_active
     else false end | if type == "boolean" then . else "invalid" end),
    ((.last_assistant_message // .["last-assistant-message"] // "")
     | if type == "string" then contains("?") else false end)
  ] | @tsv end
' <<< "$PAYLOAD" 2>/dev/null) || exit 0
IFS=$'\t' read -r is_stop native_stop continued STOP_HOOK_ACTIVE possible_question <<< "$stop_fields"
primary_scope=0
fm_primary_scope_matches "$FM_ROOT" "$STATE" && primary_scope=1
if [ "$primary_scope" = 1 ] && declare -F fm_diag_stage_next >/dev/null; then
  fm_diag_stage_next primary-checks
fi

primary_owns_session_lock() {
  [ -s "$STATE/.lock" ] || return 1
  fm_harness_cache_ancestry
  fm_session_lock_owned_by_self "$STATE"
}

# Block an unheld decision with options or a substantive closing question once.
# A bare offer to continue is not a decision; options before a question may be
# a report's numbered list and do not by themselves make it one.
# Turn state is cleared at the next user prompt, not at an intermediate Stop.
# Use the decoded final message so escaped question marks still reach the
# classifier. A statement needs no separate decision ownership check.
if [ "$possible_question" = true ] && [ "$primary_scope" = 1 ]; then
  # shellcheck source=bin/fm-session-lock-lib.sh
  . "$SCRIPT_DIR/fm-session-lock-lib.sh"
  if primary_owns_session_lock; then
    owner=$(cat "$STATE/.lock" 2>/dev/null || true)
    held=$(cat "$STATE/.captain-hold-turn" 2>/dev/null || true)
    blocked=$(cat "$STATE/.captain-decision-block" 2>/dev/null || true)
    decision=$(printf '%s' "$PAYLOAD" | jq -r '
      def option: test("^\\s*(?:[-*+]\\s+)?(?:\\*\\*)?\\(?(?:[0-9]{1,2}|[A-Za-z])[.)](?:\\*\\*)?\\s+\\S");
      def offer: test("^\\s*¿?(?:(?:should|shall|can|may)\\s+i\\s+(?:continue|proceed|go on)|(?:do you want me to|would you like me to)\\s+(?:continue|proceed|go on)|seguimos|continuamos|quieres que (?:siga|continúe|continue))\\?[*_\\s]*$"; "i");
      (.last_assistant_message // .["last-assistant-message"] // "") | split("\n") as $l
      | ([range(0; $l | length) | select(($l[.] | test("\\?[*_\\s]*$")) and ($l[.] | option | not))] | last) as $q
      | ([$l[] | select(test("\\S"))] | last) as $end
      # Options after the question, or a reply that ends on the question itself.
      | $q != null and (([$l[$q + 1:][] | select(option)] | length) >= 2 or ($end == $l[$q] and ($end | offer | not)))' 2>/dev/null || true)
    if [ "$decision" = true ] && [ -n "$owner" ] && [ "$held" != "$owner" ] && [ "$blocked" != "$owner" ]; then
      printf '%s\n' "$owner" > "$STATE/.captain-decision-block"
      echo 'Your reply ends on a question or asks the captain to choose between options with no hold this turn: register it with fm-captain-hold.sh hold, which checks standing grants and puts it in the panel, or decide and report it.' >&2
      exit 2
    fi
  fi
fi

# A verified primary checks its worker observations and current work before
# handing a normal Stop to the harness-specific supervision mechanism.
if { compgen -G "$STATE/*.meta" >/dev/null || [ -f "$FM_HOME/.tasks.toml" ] || [ -s "$STATE/.primary-backlog-next" ] ||
     compgen -G "$STATE/.post-install-continuations/*.pending" >/dev/null; } &&
  [ "$is_stop" = true ] && [ "$primary_scope" = 1 ]; then
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  if ! declare -F fm_session_lock_owned_by_self >/dev/null; then
    # shellcheck source=bin/fm-session-lock-lib.sh
    . "$SCRIPT_DIR/fm-session-lock-lib.sh"
  fi
  if primary_owns_session_lock; then
    continuation_active=0
    [ "$continued" != true ] || continuation_active=1
    # shellcheck source=bin/fm-primary-wake-lib.sh
    . "$SCRIPT_DIR/fm-primary-wake-lib.sh"
    # shellcheck source=bin/fm-timeout-lib.sh
    . "$SCRIPT_DIR/fm-timeout-lib.sh"
    # shellcheck source=/dev/null # Canonical lint root.
    . "$SCRIPT_DIR/fm-post-install-lib.sh"
    continuation_status=0
    if [ "$continuation_active" -eq 0 ] && compgen -G "$STATE/*.meta" >/dev/null; then
      if [ "${FM_DIAGNOSTICS:-1}" != 0 ] && declare -F fm_diag_step >/dev/null; then
        fm_diag_step stop-guard worker-review
      fi
      review=$(python3 -B "$SCRIPT_DIR/fm-overseer-observations.py" worker-review "$STATE" 900 --defer-to-pass --blocking --at-stop) || review='inventory unavailable'
      if [ -n "$review" ]; then
        printf 'Reconcile the current home worker inventory before ending this turn:\n%s\n' "$review" >&2
        case "$review" in
          *'pane is absent'*|*'missing worktree identity'*)
            printf '%s\n' 'Preserve the worktree, edits, handoff and holds. Verify the checkout against the launch record and the saved park note. For an authorized active task with a verified checkout and no live worker, use bin/fm-control.sh TASK relaunch --if-dead --note-file HANDOFF. Keep unresolved or held tasks intact.' \
              'After reviewing a stale registration, use python3 -B bin/fm-overseer-observations.py worker-preserve state TASK SPAWN_GEN --reason "why it must be kept". Inspect all cases with worker-review state 900.' >&2 ;;
        esac
        case "$review" in
          *'parking is incomplete'*)
            printf '%s\n' 'Keep the checkpoint, park note, board and hold intact. Check the reported refusal and bin/fm-lavish-watch.sh in-use TASK. With verified ownership and no active listener, retry bin/fm-control.sh TASK park --when-idle only after the blocker clears. Never mark the park complete by hand.' >&2 ;;
        esac
        case "$review" in
          *'pane terminal changed'*)
            printf '%s\n' 'The observed terminal does not match the launch. Verify the current pane owner and generation. A directory wait cannot transfer ownership. Do not steer, rebind or close the changed pane.' >&2 ;;
        esac
        case "$review" in
          *'foreground directory differs'*)
            printf '%s\n' 'Verify the exact worker and foreground operation. When authorized, use bin/fm-send.sh TASK to ask it to preserve local edits and return to its registered checkout at a safe point. Recheck its directory. Do not rebind, restart or close it based on this observation.' >&2 ;;
        esac
        case "$review" in
          *'[spawn_gen='*)
            printf '%s\n' 'For an outstanding requirement, use python3 -B bin/fm-overseer-observations.py worker-wait state TASK SPAWN_GEN --requirement "what remains" --owner NAME --condition "what changes next" --review-in SECONDS. Use --owner none if unassigned. This records a wait without accepting or closing work.' >&2 ;;
        esac
        continuation_status=2
      fi
    fi
    if [ "${FM_DIAGNOSTICS:-1}" != 0 ] && declare -F fm_diag_step >/dev/null; then
      fm_diag_step stop-guard continuations
    fi
    if [ "$continuation_active" -eq 0 ] && compgen -G "$STATE/.post-install-continuations/*.pending" >/dev/null; then
      fm_post_install_stop || continuation_status=$?
    fi
    fm_primary_backlog_stop "$continuation_active" || continuation_status=$?
    if [ -n "${FM_DIAG_STEP:-}" ]; then fm_diag_step stop-guard ''; fi
    [ "$continuation_status" != 2 ] || exit 2
  fi
fi

record_primary_stop_owner() {
  local owner identity
  [ "$native_stop" = true ] &&
    IFS= read -r owner 2>/dev/null < "$STATE/.lock" &&
    fm_session_lock_owned_by_self "$STATE" "$owner" &&
    identity=$(fm_pid_identity "$owner") || return 1
  PRIMARY_TURN_OWNER=$owner PRIMARY_TURN_IDENTITY=$identity
}

# The already-registered Stop entrypoint must enforce the same opt-in boundary
# as the new shim. This does not establish that either definition was loaded.
if [ "$CLAUDE_MODE" -eq 0 ] \
  && { [ -n "${FM_CODEX_NATIVE_ENDPOINT:-}" ] || [ -f "$CONFIG/codex-native-supervision.json" ]; }; then
  declare -F fm_diag_stage_next >/dev/null && fm_diag_stage_next native-eligibility
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  # shellcheck source=bin/fm-codex-native-lib.sh
  . "$SCRIPT_DIR/fm-codex-native-lib.sh"
  # Check for eligible main rows at delegation time. The native guard owns
  # the close verdict, and the native callback still owns the receipt.
  if fm_codex_native_required "$FM_ROOT" "$STATE" "$CONFIG" "$PAYLOAD" &&
    fm_supervision_poll_needed "$STATE" "$FM_WAKE_QUEUE"; then
    fm_harness_cache_ancestry
    if record_primary_stop_owner; then
      fm_wake_quota_mode main codex
      [ "$FM_WAKE_QUOTA_MODE" = all ] || exit 0
    fi
    native_status=0
    declare -F fm_diag_stage_next >/dev/null && fm_diag_stage_next native-confirmation
    printf '%s' "$PAYLOAD" | "$SCRIPT_DIR/fm-codex-stop-autoarm.sh" --native-guard || native_status=$?
    case "$native_status" in
      0|2) exit "$native_status" ;;
      *) echo 'Codex native guard failed; keep this turn open and repair it while continuing foreground supervision.' >&2; exit 2 ;;
    esac
  fi
fi

[ "$STOP_HOOK_ACTIVE" != invalid ] || exit 0
declare -F fm_diag_stage_next >/dev/null && fm_diag_stage_next scope

# --- scope precisely to a PRIMARY checkout ----------------------------------
# A genuinely-marked secondmate home runs its OWN primary firstmate session, so
# force-INCLUDE it as a guarded primary whether treehouse leased it as a linked
# worktree (git-dir != git-common-dir) or it is a git-cloned plain checkout. This
# mirrors the cd-guard's intent that a secondmate's own session is a guarded
# primary. Only an UNMARKED checkout (or one with an invalid marker) falls
# through to the linked-worktree exemption: firstmate hands out crewmate/scout
# task worktrees as genuine linked `git worktree`s (bin/fm-spawn.sh aborts
# otherwise), whose git-dir lives under the parent repo's .git/worktrees/<name>
# and differs from the common (shared) git-dir, while a main, non-worktree
# checkout has the two equal. Child worktrees never carry the gitignored marker,
# so this exempts them while guarding every real secondmate home.
[ "$primary_scope" = 1 ] || exit 0

# --- the actual predicate ----------------------------------------------------
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
if ! declare -F fm_session_lock_foreign_owner_live >/dev/null; then
  # shellcheck source=bin/fm-session-lock-lib.sh
  . "$SCRIPT_DIR/fm-session-lock-lib.sh"
fi
record_primary_stop_owner || true
# A permitted follow-up Stop ends the same owned turn. Record its boundary
# through guard_exit before returning from the one-block loop guard.
if [ "$CLAUDE_MODE" -eq 0 ] && [ "$STOP_HOOK_ACTIVE" = "true" ]; then
  exit 0
fi

BUDGET_FILE="$STATE/.turnend-claude-blocks"
BUDGET_LOCK="$STATE/.turnend-claude-blocks.lock"
OWNER_LOCK="$STATE/.claude-autoarm.lock"
FAILURE_NOTICE="$STATE/.claude-autoarm-failure-notified"
FAILURE_ALARM="$STATE/.claude-autoarm-failure-alarmed"
SESSION_ID=$(printf '%s' "$PAYLOAD" | jq -r '.session_id // "unknown"' 2>/dev/null || printf 'unknown')
budget_reset() {
  [ "$CLAUDE_MODE" -eq 1 ] || return 0
  fm_lock_try_acquire "$BUDGET_LOCK" || return 0
  rm -f "$BUDGET_FILE" 2>/dev/null || true
  fm_lock_release "$BUDGET_LOCK"
}

# One owner of the "supervision is on, let this turn end" exit contract, shared
# by every proof of supervision below.
allow_supervised_stop() {
  [ "$CLAUDE_MODE" -eq 1 ] || exit 0
  fm_failure_episode_reset "$STATE" && exit 0
  exit 2
}

declare -F fm_diag_stage_next >/dev/null && fm_diag_stage_next watcher
if fm_watcher_healthy "$STATE" "$WATCH" "$GRACE" "$FM_HOME"; then
  allow_supervised_stop
fi

# Away mode transfers supervision ownership from the watcher to the away-mode
# daemon, which runs the watcher one-shot and starts its replacement after every
# wake (bin/fm-supervise-daemon.sh). A turn boundary regularly lands in that
# hand-off, when no watcher process holds the lock and nothing is wrong, so
# requiring one here alarmed on healthy away-mode supervision. A live
# identity-matched daemon holding this home is the right owner to test for.
# The beacon half of the predicate still applies: a daemon that stops
# restarting its watcher still blocks once the beacon passes grace, and a home
# with no daemon and no watcher blocks exactly as before. It uses AFK_GRACE
# (poll-cadence-derived, see the comment above) instead of the flat $GRACE
# every other check on this page uses, so a daemon that is genuinely still
# cycling - just slower than a fixed 300s window - is not misread as down.
AFK_GRACE=${FM_GUARD_GRACE:-$(fm_poll_derived_grace)}
if [ "$(fm_path_age "$STATE/.last-watcher-beat")" -lt "$AFK_GRACE" ] \
  && fm_afk_daemon_owns_supervision "$STATE"; then
  allow_supervised_stop
fi

# The async hook checks need before claiming recovery. A verified open claim
# already covers this home, so the synchronous guard can skip the work query.
# Away mode, foreign ownership and failure accounting keep their usual path.
if [ "$CLAUDE_MODE" -eq 1 ] && [ ! -e "$STATE/.afk" ] && [ ! -e "$FAILURE_NOTICE" ] \
  && fm_autoarm_claim_open "$STATE" "$GRACE" \
  && ! fm_session_lock_foreign_owner_live "$STATE"; then
  exit 0
fi

# With coverage unproven, read the task owner before allowing an idle stop.
declare -F fm_diag_stage_next >/dev/null && fm_diag_stage_next supervision
fm_supervision_status "$STATE" "$GRACE"
if [ "$FM_SUP_NEEDED" = false ]; then
  [ -e "$FAILURE_NOTICE" ] || budget_reset
  exit 0
fi

block_stop() {
  local afk x_mode reason rule
  afk=0
  [ -e "$STATE/.afk" ] && afk=1
  x_mode=0
  [ -f "$CONFIG/x-mode.env" ] && x_mode=1
  reason=$("$SCRIPT_DIR/fm-supervision-instructions.sh" --afk "$afk" --x-mode "$x_mode" --repair-line 2>/dev/null \
    || printf '%s\n' 'tasks in flight, no live watcher - repair missing watcher supervision according to the session-start operating block before ending the turn')
  rule='━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
  {
    printf '●%s\n' "$rule"
    printf '●  TURN WOULD END BLIND - SUPERVISION IS OFF\n'
    if [ "$FM_SUP_IN_FLIGHT" -gt 0 ]; then
      printf '●  %s task(s) in flight, but no live watcher holds this home lock (last beat: %s).\n' "$FM_SUP_IN_FLIGHT" "$FM_SUP_BEACON_DESC"
    elif [ "$FM_SUP_SOURCES" -gt 0 ]; then
      printf '●  %s process-event source(s) registered, but no live watcher holds this home lock (last beat: %s).\n' "$FM_SUP_SOURCES" "$FM_SUP_BEACON_DESC"
    elif [ "$FM_SUP_CHECKS" -gt 0 ]; then
      printf '●  %s registered custom check(s), but no live watcher holds this home lock (last beat: %s).\n' "$FM_SUP_CHECKS" "$FM_SUP_BEACON_DESC"
    else
      printf '●  X-mode relay polling needs supervision, but no live watcher holds this home lock (last beat: %s).\n' "$FM_SUP_BEACON_DESC"
    fi
    if [ "$CLAUDE_MODE" -eq 1 ]; then
      printf '●  The Stop-owned auto-arm did not claim this home either, so recovery is NOT already under way.\n'
    fi
    printf '●  %s\n' "$reason"
    printf '●%s\n' "$rule"
  } >&2
  exit 2
}

# Another verified live session owns the home lock under the shared
# ancestry-or-trusted-id verdict. This session is read-only and cannot arm or
# repair supervision without
# stealing ownership, so blocking its Stop would create an impossible loop.
# Report the ownership conflict as a diagnostic and let this turn end safely;
# the owning session remains responsible for restoring the watcher.
if [ "$CLAUDE_MODE" -eq 1 ] && fm_session_lock_foreign_owner_live "$STATE"; then
  printf '{"systemMessage":"FIRSTMATE SUPERVISION IS OWNED BY ANOTHER LIVE SESSION: this read-only session cannot and should not arm or repair the watcher (lock owner pid %s). Allowing this turn to end safely; the owning session must restore supervision."}\n' \
    "$FM_SESSION_LOCK_FOREIGN_OWNER_PID"
  exit 0
fi

if [ "$CLAUDE_MODE" -eq 0 ]; then
  block_stop
fi

# --- --claude cooperative path -----------------------------------------------
# The Stop-owned auto-arm fires on the same Stop event. Give it a brief bounded
# window to prove it owns recovery for this event epoch before consuming one of
# Claude's bounded continuations.
#
# Budget accounting, under the budget lock. Sets COUNT (the session's
# consumed continuations, including this one) and BUDGET_INITIALIZED_FAILURE.
# The ledger's epoch identity is what is charged: a new epoch charges once,
# and an epoch this same invocation already charged is never charged again,
# because the wait loop above can observe one fresh terminal epoch many times
# before the block decision. Across Stops the two callers differ:
#   - observe (the allow paths in autoarm_owns_recovery): seeing an
#     already-charged epoch again is free - it is the same claim, seen again.
#   - block (the re-block path): a re-block against the epoch the previous
#     re-block already charged is a new consumed continuation, because the
#     auto-arm advanced nothing between the two Stops - it did not participate
#     at all, which is exactly the absence this budget bounds. Charging only
#     epoch changes let an inert hook (identity-gated, never fired, or failing
#     before its generation claim) freeze the ledger and the count together,
#     so the guard re-blocked without limit and the attended fail-open below
#     never became reachable.
BUDGET_CHARGED_EPOCH=
budget_account_current_epoch() {  # [observe|block]
  local mode=${1:-observe} current_epoch outcome old_session old_count old_epoch tmp initialized charged
  fm_lock_try_acquire "$BUDGET_LOCK" || return 1
  current_epoch=$(sed -n '1s/^epoch=\([0-9][0-9]*\) .*/\1/p' "$STATE/.claude-autoarm-epoch" 2>/dev/null || true)
  outcome=$(sed -n '1s/^.*outcome=\([a-z][a-z-]*\) .*$/\1/p' "$STATE/.claude-autoarm-epoch" 2>/dev/null || true)
  initialized=0
  charged=0
  COUNT=0
  if [ -f "$BUDGET_FILE" ]; then
    old_session=$(sed -n '1s/^session=//p' "$BUDGET_FILE" 2>/dev/null || true)
    old_count=$(sed -n '2s/^count=//p' "$BUDGET_FILE" 2>/dev/null || true)
    old_epoch=$(sed -n '3s/^epoch=//p' "$BUDGET_FILE" 2>/dev/null || true)
    case "$old_count" in
      ''|*[!0-9]*) old_count=0 ;;
    esac
    if [ "$old_session" = "$SESSION_ID" ]; then
      COUNT=$old_count
      if [ -n "$current_epoch" ] && [ "$old_epoch" = "$current_epoch" ]; then
        if [ "$mode" = block ] && [ "$BUDGET_CHARGED_EPOCH" != "$current_epoch" ]; then
          COUNT=$((COUNT + 1))
          charged=1
        fi
      else
        COUNT=$((COUNT + 1))
        charged=1
      fi
    fi
  fi
  if [ ! -f "$BUDGET_FILE" ] || [ "${old_session:-}" != "$SESSION_ID" ]; then
    charged=1
    case "$outcome" in
      failed|failed-suppressed)
        if [ -e "$FAILURE_NOTICE" ]; then
          initialized=1
          COUNT=0
        else
          COUNT=1
        fi
        ;;
      *) COUNT=1 ;;
    esac
  fi
  tmp="$BUDGET_FILE.tmp.$$"
  if ! printf 'session=%s\ncount=%s\nepoch=%s\n' "$SESSION_ID" "$COUNT" "$current_epoch" > "$tmp" 2>/dev/null \
    || ! mv -f "$tmp" "$BUDGET_FILE" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null || true
    fm_lock_release "$BUDGET_LOCK"
    return 1
  fi
  rm -f "$tmp" 2>/dev/null || true
  [ "$charged" -eq 0 ] || BUDGET_CHARGED_EPOCH=$current_epoch
  BUDGET_INITIALIZED_FAILURE=$initialized
  fm_lock_release "$BUDGET_LOCK"
  return 0
}

autoarm_owns_recovery() {
  local pid role outcome age
  fm_watcher_healthy "$STATE" "$WATCH" "$GRACE" "$FM_HOME" && return 0
  # An open generation claim owns recovery; fm_autoarm_claim_open in
  # bin/fm-wake-lib.sh owns the full predicate, including session reachability.
  # The outcome cases below still cover a claim that finished moments ago, so
  # a genuine handoff is not duplicated while a stale claim reaches the block.
  if fm_autoarm_claim_open "$STATE" "$GRACE"; then
    [ ! -e "$FAILURE_NOTICE" ] || budget_account_current_epoch || true
    return 0
  fi
  # Legacy shim: a pre-generation build's claim holds the owner lock with the
  # autoarm role for its whole cycle; defer to it under the legacy abandonment
  # proof so an upgrade mid-session cannot double-arm.
  pid=$(cat "$OWNER_LOCK/pid" 2>/dev/null || true)
  role=$(fm_lock_role "$OWNER_LOCK" 2>/dev/null || true)
  if fm_pid_alive "$pid" && [ "$role" = autoarm ] \
    && ! fm_autoarm_claim_abandoned "$STATE" "$GRACE"; then
    [ ! -e "$FAILURE_NOTICE" ] || budget_account_current_epoch || true
    return 0
  fi
  outcome=$(sed -n '1s/^.*outcome=\([a-z][a-z-]*\) .*$/\1/p' "$STATE/.claude-autoarm-epoch" 2>/dev/null || true)
  case "$outcome" in
    rewake)
      age=$(fm_path_age "$STATE/.claude-autoarm-epoch")
      if [ "$age" -lt "$EPOCH_FRESH" ]; then
        [ ! -e "$FAILURE_NOTICE" ] || budget_account_current_epoch || true
        return 0
      fi
      ;;
    failed)
      age=$(fm_path_age "$STATE/.claude-autoarm-epoch")
      if [ "$age" -lt "$EPOCH_FRESH" ] && [ -e "$FAILURE_NOTICE" ] \
        && budget_account_current_epoch; then
        [ "$BUDGET_INITIALIZED_FAILURE" -eq 1 ] && return 0
      fi
      ;;
    failed-suppressed)
      age=$(fm_path_age "$STATE/.claude-autoarm-epoch")
      if [ "$age" -lt "$EPOCH_FRESH" ] && [ -e "$FAILURE_NOTICE" ] \
        && budget_account_current_epoch; then
        :
      fi
      ;;
  esac
  return 1
}

terminal_fail_open() {
  local pid role old_session old_count
  [ "$COUNT" -gt "$BLOCK_BUDGET" ] || return 1
  failure_episode_verified || return 1
  [ ! -e "$FAILURE_ALARM" ] || return 1
  # A live open generation claim is a concurrent recovery decision to step
  # aside for, exactly like the legacy live-owner case below.
  fm_autoarm_claim_open "$STATE" "$GRACE" && return 2
  if ! fm_lock_try_acquire "$OWNER_LOCK"; then
    pid=$(cat "$OWNER_LOCK/pid" 2>/dev/null || true)
    role=$(fm_lock_role "$OWNER_LOCK" 2>/dev/null || true)
    # Same legacy abandonment test as autoarm_owns_recovery: a claim whose
    # ledger entry is already terminal, or whose recorded pid-identity no
    # longer matches the live pid, is not a concurrent owner to step aside
    # for. Stepping aside for one here allows the stop silently, and the
    # episode's one attended alarm would never fire, so clear the abandoned
    # claim and let this decision finish instead. Failing to clear it
    # re-blocks rather than allowing.
    if fm_pid_alive "$pid" && [ "$role" = autoarm ] \
      && ! fm_autoarm_claim_abandoned "$STATE" "$GRACE"; then
      return 2
    fi
    fm_autoarm_release_abandoned "$STATE" "$GRACE" || return 1
    fm_lock_try_acquire "$OWNER_LOCK" || return 1
  fi
  if ! fm_lock_set_role "$OWNER_LOCK" terminal-check; then
    fm_lock_release "$OWNER_LOCK"
    return 1
  fi
  if ! fm_lock_try_acquire "$BUDGET_LOCK"; then
    fm_lock_release "$OWNER_LOCK"
    return 1
  fi
  old_session=$(sed -n '1s/^session=//p' "$BUDGET_FILE" 2>/dev/null || true)
  old_count=$(sed -n '2s/^count=//p' "$BUDGET_FILE" 2>/dev/null || true)
  case "$old_count" in
    ''|*[!0-9]*) old_count=0 ;;
  esac
  role=$(fm_lock_role "$OWNER_LOCK" 2>/dev/null || true)
  if [ "$role" != terminal-check ] || [ "$old_session" != "$SESSION_ID" ] \
    || [ "$old_count" -le "$BLOCK_BUDGET" ] || ! failure_episode_verified \
    || [ -e "$FAILURE_ALARM" ]; then
    fm_lock_release "$BUDGET_LOCK"
    fm_lock_release "$OWNER_LOCK"
    return 1
  fi
  if fm_watcher_healthy "$STATE" "$WATCH" "$GRACE" "$FM_HOME"; then
    if ! fm_failure_episode_reset "$STATE" held; then
      fm_lock_release "$BUDGET_LOCK"
      fm_lock_release "$OWNER_LOCK"
      return 1
    fi
    fm_lock_release "$BUDGET_LOCK"
    fm_lock_release "$OWNER_LOCK"
    return 2
  fi
  # Re-check for a live open generation claim now that both locks are held: a
  # claimant that published "arming" between the pre-check above and the lock
  # acquisition is active recovery, and alarming over it would fire the
  # episode's one attended fail-open while a continuation is under way.
  if fm_autoarm_claim_open "$STATE" "$GRACE"; then
    fm_lock_release "$BUDGET_LOCK"
    fm_lock_release "$OWNER_LOCK"
    return 2
  fi
  if ! (set -C; : > "$FAILURE_ALARM") 2>/dev/null; then
    fm_lock_release "$BUDGET_LOCK"
    fm_lock_release "$OWNER_LOCK"
    return 1
  fi
  fm_lock_release "$BUDGET_LOCK"
  fm_lock_release "$OWNER_LOCK"
  return 0
}

failure_episode_verified() {
  local outcome
  [ ! -e "$STATE/.afk" ] || return 1
  [ -e "$FAILURE_NOTICE" ] || return 1
  outcome=$(sed -n '1s/^.*outcome=\([a-z][a-z-]*\) .*$/\1/p' "$STATE/.claude-autoarm-epoch" 2>/dev/null || true)
  case "$outcome" in
    failed|failed-suppressed) return 0 ;;
    *) return 1 ;;
  esac
}

# Bound elapsed time too: predicate work can dominate the poll sleeps under load.
declare -F fm_diag_stage_next >/dev/null && fm_diag_stage_next autoarm
sync_deadline=$((SECONDS + (SYNC_WAIT_MS + 999) / 1000))
i=0
while [ "$i" -lt $((SYNC_WAIT_MS / 100)) ] && [ "$SECONDS" -lt "$sync_deadline" ]; do
  if autoarm_owns_recovery; then
    if fm_watcher_healthy "$STATE" "$WATCH" "$GRACE" "$FM_HOME"; then
      fm_failure_episode_reset "$STATE" || exit 2
    fi
    exit 0
  fi
  sleep 0.1
  i=$((i + 1))
done
if autoarm_owns_recovery; then
  if fm_watcher_healthy "$STATE" "$WATCH" "$GRACE" "$FM_HOME"; then
    fm_failure_episode_reset "$STATE" || exit 2
  fi
  exit 0
fi

# The auto-arm genuinely failed to establish: consume the bounded re-block
# budget before considering the verified one-time attended fail-open.
budget_account_current_epoch block || block_stop
terminal_fail_open
terminal_status=$?
if [ "$terminal_status" -eq 0 ]; then
  if [ "$FM_SUP_IN_FLIGHT" -gt 0 ]; then
    NEED_DESC="$FM_SUP_IN_FLIGHT task(s) in flight"
  elif [ "$FM_SUP_SOURCES" -gt 0 ]; then
    NEED_DESC="$FM_SUP_SOURCES process-event source(s) registered"
  elif [ "$FM_SUP_CHECKS" -gt 0 ]; then
    NEED_DESC="$FM_SUP_CHECKS registered custom check(s)"
  else
    NEED_DESC="X-mode relay polling active"
  fi
  printf '{"systemMessage":"FIRSTMATE SUPERVISION IS GENUINELY DOWN: %s, the Stop-owned auto-arm exhausted its bounded retries and one failure notice, no watcher or automatic continuation exists, and the block budget is exhausted. Keep this session attended and diagnose the automatic Stop-hook and watcher startup before relying on unattended supervision."}\n' "$NEED_DESC"
  exit 0
fi
[ "$terminal_status" -eq 2 ] && exit 0
block_stop
