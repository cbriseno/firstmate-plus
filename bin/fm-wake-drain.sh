#!/usr/bin/env bash
# Present durable watcher wake records, retire rows no actor could ever consume,
# optionally acknowledge one or more handled records with --ack SEQUENCE[,SEQUENCE...],
# annotate every unread line for validated signal status keys, surface unread
# informational status lines, latest captain-facing statuses not covered by a
# newer branch outcome, OPEN DECISIONS, captain-call record divergence, and on
# a supervision-host home the supervision session's new and unprocessed
# outcomes (BRANCH OUTCOMES), then assert liveness.
# A drain with a worker decision includes current home captain rules for its
# rule check, with oversized rule files left available at their paths.
#
# A main caller can fingerprint one known queued identity with
# --fingerprint-row SEQUENCE KIND KEY, then present it with
# --select SEQUENCE KIND KEY --fingerprint SHA256. The lookup emits only the
# digest. Selection emits the stored row alone, then records proof and prints
# the matching --ack command with its fingerprint and recovery generation.
# In local operation an ordinary drain presents every local row and leaves
# remote replies queued until it ends (fm_wake_pause_held).
# The manual queue fallback is for actors without a native receiver. A pipe,
# filter or truncated tool result can hide output after it leaves this script.
# Native receivers establish delivery through fm-wake-lib.sh instead.
# When a verified native receiver owns the queue, a drain reports that owner
# and leaves every row queued. Its status appendix (progress reconciliation,
# outcome backstop, OPEN DECISIONS, record divergence) is
# printed once per lock owner and content: a byte-identical repeat for the
# same live owner becomes one line, and a changed appendix, a new owner or
# harness, an unverified receiver, or manual fallback prints it in full.
# --full includes deferred records. --startup always presents current work
# for a cold start, relay or context re-emit. Unread lines are never memoized.
# Its ready-result notices display the live branch, while selected rows and
# acknowledgement records retain their stored identities.
#
# Keep sequence-bound row consumption independent from generation-bound episode
# retirement; docs/watcher-continuity.md owns the recovery contract.
# Every scratch file this script mints (.main-eligible-rows.tmp.*,
# .wake-rows.consume.*, .wake-queue.retire.*, .wake-queue.ack.*,
# .wake-queue.actor-view.*) is created and removed under the queue lock, so one
# found while taking that lock was left by a drain that died mid-write; each
# locked drain rotates such leftovers away before doing anything else.
# FM_STATUS_PRESENTATION_LOCK_TIMEOUT sets the positive whole-second wait for
# presentation-path locks (default 10); queue mutation locks remain blocking.
set -u

SCRIPT_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; cd "${d:-/}" && pwd)"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-line-cap-lib.sh
. "$SCRIPT_DIR/fm-line-cap-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
# shellcheck source=bin/fm-supervision-engine-lib.sh
. "$SCRIPT_DIR/fm-supervision-engine-lib.sh"
# shellcheck source=bin/fm-afk-contract.sh
. "$SCRIPT_DIR/fm-afk-contract.sh"
# shellcheck source=bin/fm-diag.sh
. "$SCRIPT_DIR/fm-diag.sh"
# Every step records its duration (fm_diag_step, operation wake-drain).
fm_diag_step wake-drain setup

DRAIN_TMP=
DRAIN_VIEW_TMP=
DRAIN_READY_TMP=
DRAIN_LOCK_HELD=false
RAW_ROWS=
RECOVERY_MARKER="$STATE/.watcher-down"
RECOVERY_MARKER_TOKEN=
RECOVERY_ACK_REQUIRED=false
RECOVERY_ACK_MOVED=false
ACK_SEQUENCE=
ACK_GENERATION=
ACK_REMOVED=0
ACK_FINGERPRINTS=
ACK_NOTICE_FINGERPRINTS=
SCOPE_MODE=
SCOPE_SEQUENCE=
SCOPE_KIND=
SCOPE_KEY=
SCOPE_FINGERPRINT=
SCOPED_PRESENTATIONS="$STATE/.wake-scoped-presentations"
PRESENTATION_LOCK_TIMEOUT=${FM_STATUS_PRESENTATION_LOCK_TIMEOUT:-10}
BRANCH_OUTCOMES_RC=0
FULL_PRESENTATION=0
# Set only for a verified native receiver's live lock owner (header).
STATUS_APPENDIX_OWNER=
STATUS_APPENDIX_MEMO="$STATE/.wake-status-appendix-shown"
case "$PRESENTATION_LOCK_TIMEOUT" in ''|*[!0-9]*|0) PRESENTATION_LOCK_TIMEOUT=10 ;; esac

# --- per-actor consume (docs/watcher-continuity.md "Per-actor acknowledgement") --
# main (FM_SUPERVISION_ACTOR unset or "main", via fm-lease-lib.sh's fm_lease_actor
# - the same actor identity fm-send.sh/fm-control.sh/fm-teardown.sh already use)
# claims every row not already granted to branch, then drains and acks only
# that claimed set. branch (FM_SUPERVISION_ACTOR=branch, injected
# deterministically by the Pi branch extension's bash tool - never agent
# memory) drains and acks only the row set the extension granted to it.
# bin/lib/fm-branch-dispatch.ts is the single owner of that
# eligibility classification (which signal/stale rows resolve to a known
# project, and the existing all-unread-rows-safe rule for a heartbeat); this
# script never reclassifies a row itself, it only consumes the extension's
# already-computed verdict. The extension writes the exact eligible sequence
# numbers to ELIGIBLE_ROWS_FILE under the queue lock, immediately before every
# branch prompt, so the file is always fresh for the one wake that prompt is about to
# handle (the branch drains and acks exactly once per prompt, serialized by
# its own branchChain, before the next wake can overwrite the file).
# A row whose sequence number is not in that file is left completely
# untouched by a branch-actor drain or ack, no matter its sequence number
# relative to what the branch presents or consumes - that per-row scoping,
# not a cutoff comparison, is what makes a mixed main-only + task-local queue
# safe to split: the branch's ack can never remove a row it was not granted,
# so it can never swallow a main-owned row still waiting for main.
ACTOR=$(fm_lease_actor) || exit 2
ELIGIBLE_ROWS_FILE="$STATE/.branch-eligible-rows"
ELIGIBLE_OWNER_FILE="$STATE/.branch-eligible-owner"
MAIN_ROWS_FILE="$STATE/.main-eligible-rows"
PRESENTED_FILE=$FM_WAKE_PRESENTED_FILE
DIAG_ACTOR=$ACTOR
[ "${FM_WAKE_DIAG_ACTOR:-}" != daemon ] || DIAG_ACTOR=daemon

rows_file_valid() { fm_wake_grant_rows_valid "$1"; }

# rotate_scratch_locked: remove scratch a dead drain left behind (header).
rotate_scratch_locked() {
  local scratch
  fm_wake_clean_worker_offer_scratch_locked || true
  for scratch in "$STATE"/.main-eligible-rows.tmp.* "$STATE"/.wake-rows.consume.* \
    "$STATE"/.wake-queue.retire.* "$STATE"/.wake-queue.ack.* "$STATE"/.wake-queue.actor-view.*; do
    [ -e "$scratch" ] || [ -L "$scratch" ] || continue
    rm -f -- "$scratch"
  done
}

reclaim_stale_branch_grant_locked() {
  [ -e "$ELIGIBLE_ROWS_FILE" ] || [ -L "$ELIGIBLE_ROWS_FILE" ] || return 0
  if ! fm_wake_branch_grant_live "$ELIGIBLE_ROWS_FILE" "$ELIGIBLE_OWNER_FILE"; then
    rm -f -- "$ELIGIBLE_ROWS_FILE" "$ELIGIBLE_OWNER_FILE"
  fi
}

# Retire obsolete notices and rows no actor can ever consume. A claim, a presentation, and an
# acknowledgement all require the five appended fields and a numeric sequence,
# so a truncated or corrupted row is counted as queued while it can never be
# presented and can never be named by an --ack cutoff: left alone it
# wedges the queue for good. Main owns that repair - a branch grant can only
# name sequences that were structurally valid when it was published - and it
# runs under the queue lock, so no concurrent append is observed half-written.
# A repair that cannot be written (state/ full, unwritable, unreadable) is
# reported and never fatal: the usable rows are still presentable and
# acknowledgeable, and failing the whole drain would strand them too.
retire_unconsumable_rows_locked() {  # [dead-only: keep malformed rows for review]
  local retired unusable invalid obsolete queued kept row epoch seq kind key payload mode keep_invalid=0
  [ "${1:-}" != dead-only ] || keep_invalid=1
  [ -f "$FM_WAKE_QUEUE" ] || return 0
  if DRAIN_TMP=$(mktemp "$STATE/.wake-queue.retire.XXXXXX") \
    && chmod 0600 "$DRAIN_TMP" \
    && unusable=$(awk -F '\t' -v keep="$DRAIN_TMP" -v keep_invalid="$keep_invalid" '
      NF >= 5 && $2 ~ /^[0-9]+$/ { print > keep; next }
      keep_invalid == 1 { printf "%s\n", $0 > keep; next }
      { shown++; if (shown <= 20) printf "wake drain:   %s\n", $0 }
      END { if (shown > 20) printf "wake drain:   ... %d further unusable row(s) not shown\n", shown - 20 }
    ' < <(
      while IFS= read -r row || [ -n "$row" ]; do
        IFS=$'\t' read -r epoch seq kind key payload _ <<< "$row"
        # The row a scoped presentation showed stays until its acknowledgement.
        # Bash 3.2 cannot parse a case pattern here inside both substitutions.
        mode=''
        [[ ",$ACK_SEQUENCE," != *",$seq,"* ]] || mode=ack
        if [ "$kind" = check ] && fm_wake_result_retired "$key" "$payload" "$mode" "$epoch" "$seq" &&
          ! { [ -f "$SCOPED_PRESENTATIONS" ] && grep -q "^$seq " "$SCOPED_PRESENTATIONS"; }; then continue; fi
        printf '%s\n' "$row"
      done < "$FM_WAKE_QUEUE"
    )); then
    queued=$(awk 'END { print NR }' "$FM_WAKE_QUEUE")
    kept=$(awk 'END { print NR }' "$DRAIN_TMP")
    retired=$(( queued - kept ))
    invalid=0
    [ "$keep_invalid" = 1 ] || invalid=$(awk -F '\t' 'NF < 5 || $2 !~ /^[0-9]+$/ { n++ } END { print n + 0 }' "$FM_WAKE_QUEUE")
    obsolete=$(( retired - invalid ))
    if [ "$retired" -eq 0 ]; then
      rm -f -- "$DRAIN_TMP"
      DRAIN_TMP=
      return 0
    fi
    if _fm_atomic_replace "$DRAIN_TMP" "$FM_WAKE_QUEUE"; then
      DRAIN_TMP=
      # Scoped claims keep every owned sequence; drop the ones just retired.
      if [ -f "$MAIN_ROWS_FILE" ] && [ ! -L "$MAIN_ROWS_FILE" ] &&
        DRAIN_TMP=$(mktemp "$STATE/.main-eligible-rows.tmp.XXXXXX"); then
        if awk -F '\t' 'NR == FNR { if ($2 ~ /^[0-9]+$/) q[$2] = 1; next } $1 in q' \
          "$FM_WAKE_QUEUE" "$MAIN_ROWS_FILE" > "$DRAIN_TMP"; then
          write_rows_file_locked "$MAIN_ROWS_FILE" "$DRAIN_TMP" || rm -f -- "$DRAIN_TMP"
        else
          rm -f -- "$DRAIN_TMP"
        fi
        DRAIN_TMP=
      fi
      if [ "$invalid" -gt 0 ]; then
        printf 'wake drain: retired %s unusable queue row(s) that carried no sequence to present or acknowledge:\n%s\n' \
          "$invalid" "$unusable" >&2
      fi
      [ "$obsolete" -eq 0 ] || printf 'wake drain: retired %s obsolete queue row(s).\n' "$obsolete" >&2
      return 0
    fi
  fi
  printf 'wake drain: unusable queue row(s) could not be retired (check that %s is readable and %s is writable); continuing with the rows that remain usable\n' \
    "$FM_WAKE_QUEUE" "$STATE" >&2
}

# One bounded line naming the rows a live branch grant is holding, so a main
# drain with nothing of its own never looks like a silently swallowed wake.
print_branch_held_notice() {
  local held seqs
  held=$(fm_wake_actor_pending_count branch "$ELIGIBLE_ROWS_FILE" "$ELIGIBLE_OWNER_FILE") || return 0
  [ "$held" -gt 0 ] || return 0
  seqs=$(fm_wake_grant_rows_valid "$ELIGIBLE_ROWS_FILE" \
    && awk 'NR <= 20 { printf "%s%s", (NR > 1 ? "," : ""), $1 } END { if (NR > 20) printf ",..." }' \
      "$ELIGIBLE_ROWS_FILE")
  printf 'WAKE ROWS HELD BY SUPERVISION BRANCH: %s queued row(s) (%s) are granted to the live supervision branch, which presents and acknowledges them.\n' \
    "$held" "${seqs:-unknown}"
}

write_rows_file_locked() { # <target> <source>
  local target=$1 source=$2
  if [ ! -s "$source" ]; then
    rm -f -- "$target" "$source"
    return
  fi
  chmod 0600 "$source" || return 1
  _fm_atomic_replace "$source" "$target"
}

# The fallback can prove its own successful write. It cannot see whether the
# calling terminal, tool or downstream filter showed those bytes to an agent.
record_fallback_presentation() {
  local presentations
  [ -n "$1" ] || return 0
  presentations=$(fm_wake_clock_locked /dev/null "$DRAIN_VIEW_TMP" "$1") || return 0
  fm_wake_emit_presentations "$DIAG_ACTOR" "$presentations" "$1" fallback-output
}

# claim_main_rows_locked: claim every unreserved queued row for main.
# A scoped presentation adds only its one verified row and keeps other claims.
claim_main_rows_locked() {
  local ready=${1:-$DRAIN_READY_TMP} held=${2:-/dev/null} branch=$ELIGIBLE_ROWS_FILE scoped='' claims=''
  if [ "$SCOPE_MODE" = select ]; then
    scoped=1
    # The scoped caller has already checked the live grant for this row.
    branch=/dev/null
  elif [ -f "$SCOPED_PRESENTATIONS" ] && [ ! -L "$SCOPED_PRESENTATIONS" ]; then
    claims=$SCOPED_PRESENTATIONS
  fi
  DRAIN_TMP=$(mktemp "$STATE/.main-eligible-rows.tmp.XXXXXX") || return 1
  (set -o pipefail; awk -F '\t' -v branch="$branch" -v main="$MAIN_ROWS_FILE" -v scoped="$scoped" \
    -v claims="$claims" -v queue="$FM_WAKE_QUEUE" -v held="$held" '
    BEGIN {
      while ((getline line < branch) > 0) reserved[line]=1
      while ((getline line < main) > 0) owned[line]=1
      while ((getline line < held) > 0) {
        if (split(line, row, FS) >= 5 && row[3] == "check" && row[4] ~ /^worker-message:/ && (row[2] in owned)) pending[row[2]]=1
      }
      # A resolved row can still have an outstanding scoped receipt. Keep
      # its existing claim only while the same sequence remains queued.
      if (claims != "") {
        while ((getline line < claims) > 0) {
          split(line, receipt, " ")
          if (receipt[1] in owned) pending[receipt[1]]=1
        }
      }
      while ((getline line < queue) > 0) {
        if (split(line, row, FS) >= 5 && (row[2] in pending) && !(row[2] in reserved))
          present[row[2]]=1
      }
    }
    NF >= 5 && $2 ~ /^[0-9]+$/ {
      present[$2]=1
      if (!($2 in reserved)) owned[$2]=1
    }
    END { for (seq in owned) if (scoped || seq in present) print seq }
  ' "$ready" | LC_ALL=C sort -n > "$DRAIN_TMP") || return 1
  [ "${3:-}" != defer ] || return 0
  write_rows_file_locked "$MAIN_ROWS_FILE" "$DRAIN_TMP" || return 1
  DRAIN_TMP=
}

consume_actor_rows_locked() { # <rows-file> <comma-separated sequences>
  local rows=$1 cutoff=$2
  if [ ! -e "$rows" ] && [ ! -L "$rows" ]; then
    return 0
  fi
  DRAIN_TMP=$(mktemp "$STATE/.wake-rows.consume.XXXXXX") || return 1
  awk -v cutoff="$cutoff" '$1 ~ /^[0-9]+$/ && !index("," cutoff ",", "," $1 ",") { print $1 }' "$rows" > "$DRAIN_TMP" || return 1
  write_rows_file_locked "$rows" "$DRAIN_TMP" || return 1
  DRAIN_TMP=
}

# A branch-actor drain or ack requires a snapshot to already exist and name at
# least one row. The extension always writes a non-empty snapshot before it
# ever prompts the branch (an empty eligible set means no prompt at all), so a
# missing or empty file here means this ran outside that handoff - a wiring
# bug, never "nothing eligible" - and must fail loudly rather than silently
# draining or acking nothing.
require_branch_eligible_rows() {
  rows_file_valid "$ELIGIBLE_ROWS_FILE" || {
    echo "wake drain: no branch-eligible row snapshot at $ELIGIBLE_ROWS_FILE; refusing to guess what this actor may consume" >&2
    return 1
  }
}

usage() {
  printf '%s\n' \
    'usage: fm-wake-drain.sh [--ack SEQUENCE[,SEQUENCE...] --recovery-generation GENERATION [--fingerprint SHA256]]' \
    '       fm-wake-drain.sh --full | --startup' \
    '       fm-wake-drain.sh --fingerprint-row SEQUENCE KIND KEY' \
    '       fm-wake-drain.sh --select SEQUENCE KIND KEY --fingerprint SHA256' \
    'Manual fallback for actors without a native receiver. Output can be filtered or truncated downstream.' \
    '--full includes deferred work. --startup repeats the current status appendix for a new context.'
}

case "${1:-}" in
  '') ;;
  --help) usage; exit 0 ;;
  --full|--startup)
    [ "$#" -eq 1 ] || { usage >&2; exit 2; }
    FULL_PRESENTATION=${1#--}
    ;;
  --fingerprint-row|--select)
    SCOPE_MODE=${1#--}
    SCOPE_SEQUENCE=${2:-} SCOPE_KIND=${3:-} SCOPE_KEY=${4:-}
    [ -n "$SCOPE_KIND" ] && [ -n "$SCOPE_KEY" ] || { usage >&2; exit 2; }
    if [ "$SCOPE_MODE" = select ]; then
      [ "$#" -eq 6 ] && [ "${5:-}" = --fingerprint ] || { usage >&2; exit 2; }
      SCOPE_FINGERPRINT=$6
    else
      [ "$#" -eq 4 ] || { usage >&2; exit 2; }
    fi
    ;;
  --ack)
    ACK_SEQUENCE=${2:-}
    case "$ACK_SEQUENCE" in ''|*[!0-9,]*|,*|*,|*,,*) echo "wake drain: invalid acknowledgement sequence" >&2; exit 2 ;; esac
    [ "${3:-}" = --recovery-generation ] \
      || { echo "wake drain: acknowledgement requires its recovery generation" >&2; exit 2; }
    ACK_GENERATION=${4:-}
    case "$ACK_GENERATION" in ''|*[!A-Za-z0-9._-]*) echo "wake drain: invalid recovery generation" >&2; exit 2 ;; esac
    if [ "$#" -eq 6 ] && [ "${5:-}" = --fingerprint ]; then
      SCOPE_MODE=ack SCOPE_SEQUENCE=$ACK_SEQUENCE SCOPE_FINGERPRINT=$6
    else
      [ "$#" -eq 4 ] || { usage >&2; exit 2; }
    fi
    ;;
  *) usage >&2; exit 2 ;;
esac
if [ -n "$SCOPE_MODE" ]; then
  [ "$ACTOR" = main ] || { echo 'wake drain: explicit row scope requires the main actor' >&2; exit 2; }
  case "$SCOPE_SEQUENCE" in ''|0*|*[!0-9]*) echo 'wake drain: explicit scope requires one sequence' >&2; exit 2 ;; esac
  if [ "$SCOPE_MODE" != fingerprint-row ]; then
    if [[ "$SCOPE_FINGERPRINT" == *[!0-9a-f]* ]] || [ "${#SCOPE_FINGERPRINT}" -ne 64 ]; then
      echo 'wake drain: invalid row fingerprint' >&2
      exit 2
    fi
  fi
fi

[ "$ACTOR" != branch ] || require_branch_eligible_rows || exit 1

# Defense in depth for the supervision chain: this script runs at the top of
# every wake-handling and recovery turn, so assert supervision health here too. A
# lapsed supervision chain then surfaces on a plain drain-and-handle turn, not
# only when a guarded supervision script (fm-peek/fm-send/...) happens to run.
# Reuse fm-guard.sh's model-aware alarm and FM_GUARD_GRACE instead of duplicating
# its supervision verdict. Under Claude's between-turns auto-arm model, a normal
# fire leaves a recent beacon well inside grace and stays silent mid-turn. Under
# the Pi extension model, a fresh beacon also stays silent during a genuinely
# unheld-lock hand-off only while the live session proves extension ownership.
# Persistent-watcher models still require the live identity-matched watcher.
# Never let a guard hiccup change the drain's exit status.
assert_watcher_liveness() {
  "$SCRIPT_DIR/fm-guard.sh" || true
}

# Mark presentation-stage inactive terminal outcomes only after the handling
# turn has completed and before this acknowledgement consumes its queue rows.
# The helper ignores non-presentation and legacy keys, so this is a narrow
# receipt path rather than a second interpretation of general check wakes.
inactive_outcome_fingerprints() { # <comma-separated sequences> <key-prefix> [<rows-file>]
  local cutoff=$1 prefix=$2 rows=${3:-} epoch seq kind key payload
  while IFS=$'\t' read -r epoch seq kind key payload; do
    [ "$kind" = check ] || continue
    case "$seq" in ''|*[!0-9]*) continue ;; esac
    case ",$cutoff," in *",$seq,"*) ;; *) continue ;; esac
    if [ -n "$rows" ] && ! grep -qxF "$seq" "$rows"; then continue; fi
    case "$key" in
      "$prefix"*) printf '%s\n' "${key#"$prefix"}" ;;
    esac
  done < "$FM_WAKE_QUEUE"
}

acknowledge_inactive_outcomes() { # <mode> <newline-separated-fingerprints>
  local mode=$1 fingerprints=$2 fingerprint
  while IFS= read -r fingerprint; do
    [ -n "$fingerprint" ] || continue
    "$SCRIPT_DIR/fm-inactive-reconcile.sh" "$mode" "$fingerprint" || return 1
  done <<< "$fingerprints"
}

BRANCH_OUTCOME_INDEX_VERSION=fm-branch-outcome-index-v1
BRANCH_OUTCOME_INDEX_MAX_BYTES=512
BRANCH_OUTCOME_INDEX_STATE=ok
BRANCH_OUTCOME_INDEX_ENDPOINT=
BRANCH_OUTCOME_INDEX_IDENT=
STATUS_OUTCOME_BACKSTOP_ACKNOWLEDGED=
outcome_index_ready_ok() { # <ready-path>
  local seq
  [ -f "$1" ] && [ -r "$1" ] && [ ! -L "$1" ] || return 1
  seq=$(LC_ALL=C command cat "$1" 2>/dev/null) || return 1
  case "$seq" in ''|*[!0-9]*) return 1 ;; esac
  return 0
}

load_branch_outcome_index() { # <task>
  local task=$1 path data version seq endpoint ident extra size
  BRANCH_OUTCOME_INDEX_STATE=ok
  BRANCH_OUTCOME_INDEX_ENDPOINT=
  BRANCH_OUTCOME_INDEX_IDENT=
  case "$task" in ''|*[!A-Za-z0-9._-]*) return 0 ;; esac
  path="$STATE/.$task.branch-outcome-index"
  [ -e "$path" ] || [ -L "$path" ] || return 0
  if [ ! -f "$path" ] || [ ! -r "$path" ] || [ -L "$path" ]; then
    BRANCH_OUTCOME_INDEX_STATE=invalid
    return 0
  fi
  size=$(_fm_status_file_size "$path") || { BRANCH_OUTCOME_INDEX_STATE=invalid; return 0; }
  size=${size//[[:space:]]/}
  case "$size" in ''|*[!0-9]*) BRANCH_OUTCOME_INDEX_STATE=invalid; return 0 ;; esac
  if [ "$size" -gt "$BRANCH_OUTCOME_INDEX_MAX_BYTES" ]; then
    BRANCH_OUTCOME_INDEX_STATE=invalid
    return 0
  fi
  data=$(LC_ALL=C command cat "$path" 2>/dev/null) \
    || { BRANCH_OUTCOME_INDEX_STATE=invalid; return 0; }
  case "$data" in *$'\n'*) BRANCH_OUTCOME_INDEX_STATE=invalid; return 0 ;; esac
  IFS=$'\t' read -r version seq endpoint ident extra <<EOF
$data
EOF
  if [ "$version" != "$BRANCH_OUTCOME_INDEX_VERSION" ] || [ -n "$extra" ]; then
    BRANCH_OUTCOME_INDEX_STATE=invalid
    return 0
  fi
  case "$seq:$endpoint" in *[!0-9:]*) BRANCH_OUTCOME_INDEX_STATE=invalid; return 0 ;; esac
  [ -n "$seq" ] && [ -n "$endpoint" ] && [ -n "$ident" ] \
    && [ "${#seq}" -le 16 ] && [ "${#endpoint}" -le 16 ] \
    && [ "$seq" -le 9007199254740991 ] && [ "$endpoint" -le 9007199254740991 ] \
    || { BRANCH_OUTCOME_INDEX_STATE=invalid; return 0; }
  BRANCH_OUTCOME_INDEX_ENDPOINT=$endpoint
  BRANCH_OUTCOME_INDEX_IDENT=$ident
}

print_status_outcome_backstop_section() {  # <task-and-endpoint-snapshot>
  local snapshot=$1 task endpoint ident event event_endpoint line verb key presented_end store lock ready silent
  local candidates='' latest row
  local output='' used=0 shown=0 omitted=0 bytes item_bytes=220 global_bytes=4000 rc=0
  local _FM_PM_STATE='' _FM_PM_INDEX='' _FM_PM_BAD=0 _FM_PM_MISSING=0
  [ "$ACTOR" = main ] || return 0

  store="$STATE/branch-outcomes.jsonl"
  lock="$STATE/.branch-outcomes.lock"
  if [ -e "$store" ] || [ -L "$store" ]; then
    if [ ! -f "$store" ] || [ ! -r "$store" ] || [ -L "$store" ]; then
      printf 'STATUS OUTCOME BACKSTOP SKIPPED: branch outcome history could not be read safely; repair it before relying on drain recovery.\n'
      return 0
    fi
    if ! fm_lock_acquire_wait_bounded "$lock" "$PRESENTATION_LOCK_TIMEOUT"; then
      printf 'STATUS OUTCOME BACKSTOP SKIPPED: branch outcome history is busy; retry on the next drain.\n'
      return 0
    fi
    ready="$STATE/.branch-outcome-index-ready"
    if ! outcome_index_ready_ok "$ready"; then
      if ! "$SCRIPT_DIR/fm-branch-outcome.sh" processed-init --held-lock >/dev/null 2>&1 \
        || ! outcome_index_ready_ok "$ready"; then
        fm_lock_release "$lock"
        printf 'STATUS OUTCOME BACKSTOP SKIPPED: bounded outcome indexes could not be rebuilt because the outcome store is unsafe; repair it before relying on drain recovery.\n'
        return 0
      fi
    fi
  fi

  STATUS_OUTCOME_BACKSTOP_ACKNOWLEDGED=
  # The presentation lock is held: the manifest is read once for every task.
  status_presentation_manifest_load "$STATE" || :
  while IFS=$'\t' read -r task endpoint ident; do
    [ -n "$task" ] || continue
    # Reuse this pass's identity and size to select candidates. The latest
    # event reader independently revalidates the file before presentation.
    status_outcome_backstop_cursor_offset_to presented_end "$STATE/$task.status" "$ident" "$endpoint" || { rc=1; break; }
    [ "$presented_end" -lt "$endpoint" ] || continue
    candidates+="$task"$'\t'"$endpoint"$'\t'"$ident"$'\n'
  done <<< "$snapshot"
  if [ "$rc" -eq 0 ]; then
    latest=$(status_snapshot_latest_events "$STATE" "$candidates") || rc=1
  fi
  while [ "$rc" -eq 0 ] && IFS= read -r row; do
    [ -n "$row" ] || continue
    task=${row%%$'\t'*}; row=${row#*$'\t'}
    endpoint=${row%%$'\t'*}; row=${row#*$'\t'}
    ident=${row%%$'\t'*}; row=${row#*$'\t'}
    event_endpoint=${row%%$'\t'*}; event=${row#*$'\t'}
    status_outcome_backstop_cursor_offset_to presented_end "$STATE/$task.status" "$ident" "$endpoint" || continue
    [ "$presented_end" -lt "$event_endpoint" ] || continue
    # A latest event this section leaves silent (routine, keyed for the
    # decision fold, or covered by a branch outcome) stays silent, so its
    # receipt advances like a presented one's; otherwise every drain re-read
    # each such task's file to reach the same verdict.
    silent="$task"$'\t'"$event_endpoint"$'\n'
    if ! status_is_captain_relevant "$event"; then
      STATUS_OUTCOME_BACKSTOP_ACKNOWLEDGED+=$silent
      continue
    fi
    status_line_verb "$event" verb
    case "$verb" in
      needs-decision|blocked)
        key=$(_fm_decision_key "$event") || key=
        # Parseable decisions belong exclusively to the durable fold. That
        # includes reserved-key transitions the fold rejects; resurfacing one
        # here would let a foreign writer bypass the namespace guard. A line
        # with malformed key syntax has no fold representation, so the
        # captain-facing backstop remains its only safe presentation path.
        if [ -n "$key" ]; then
          STATUS_OUTCOME_BACKSTOP_ACKNOWLEDGED+=$silent
          continue
        fi
        ;;
    esac
    load_branch_outcome_index "$task"
    if [ "$BRANCH_OUTCOME_INDEX_STATE" != ok ]; then
      rc=2
      break
    fi
    if [ -n "$BRANCH_OUTCOME_INDEX_ENDPOINT" ] \
      && [ "$BRANCH_OUTCOME_INDEX_IDENT" = "$ident" ] \
      && [ "$BRANCH_OUTCOME_INDEX_ENDPOINT" -ge "$event_endpoint" ]; then
      STATUS_OUTCOME_BACKSTOP_ACKNOWLEDGED+=$silent
      continue
    fi

    line="$task $event"
    fm_cap_line_var "$line" $((item_bytes - 1))
    line=$FM_LINE_CAP_LINE
    bytes=$(( ${#line} + 1 ))
    if [ $((used + bytes)) -gt "$global_bytes" ]; then
      omitted=$((omitted + 1))
      continue
    fi
    output="$output$line
"
    STATUS_OUTCOME_BACKSTOP_ACKNOWLEDGED+=$silent
    used=$((used + bytes))
    shown=$((shown + 1))
  done <<< "${latest:-}"

  if [ -e "$store" ] || [ -L "$store" ]; then fm_lock_release "$lock"; fi
  if [ "$rc" -eq 1 ]; then return 1; fi
  if [ "$rc" -eq 2 ]; then
    printf 'STATUS OUTCOME BACKSTOP SKIPPED: a bounded task outcome index could not be read safely; repair it before relying on drain recovery.\n'
    STATUS_OUTCOME_BACKSTOP_ACKNOWLEDGED=
    return 0
  fi
  [ "$shown" -gt 0 ] || [ "$omitted" -gt 0 ] || return 0
  printf 'STATUS OUTCOME BACKSTOP (newest captain-facing task event has no covering branch outcome):\n' || return 1
  printf '%s' "$output" || return 1
  if [ "$omitted" -gt 0 ]; then
    printf 'STATUS OUTCOME BACKSTOP: %d more omitted (byte cap)\n' "$omitted" || return 1
  fi
}

# Print still-unread informational status lines (note: answers and pending-reply
# resolutions) that the OPEN DECISIONS fold never carries. Uses the same
# cursor-backed unread span as the annotation path, and runs on every drain -
# including the empty-queue fast path - so a buried answer cannot be swallowed
# when the fold later advances the cursor. Prints nothing when nothing is
# unread, which is the common case.
print_unread_status_section() {  # <task-TAB-line rows from status_scan_presented_snapshot>
  local unread=${1:-} task line shown=0

  [ -n "$unread" ] || return 0

  while IFS=$'\t' read -r task line; do
    [ -n "$task" ] || continue
    [ -n "$line" ] || continue
    line="$task $line"
    if [ "$shown" -eq 0 ]; then
      printf 'UNREAD STATUS (new since last drain, not re-printed after this presentation):\n' || return 1
    fi
    printf '%s\n' "$line" || return 1
    shown=$((shown + 1))
  done <<EOF
$unread
EOF

  [ "$shown" -gt 0 ] || return 0
}

# Put current home rules beside the decision at the point of use. The global
# instructions and supervisor contract are already part of the primary's
# instructions. Bound the additional digest, and never show a partial rule file.
print_open_decision_rules() {
  local data=${FM_DATA_OVERRIDE:-$FM_HOME/data} file rules remaining=12000 LC_ALL=C
  for file in "$data"/captain*.md; do
    [ -f "$file" ] && [ ! -L "$file" ] || continue
    rules=''
    IFS= read -r -d '' -n "$((remaining + 1))" rules < "$file" || true
    [ -n "$rules" ] || [ -s "$file" ] || continue
    if [ -z "$rules" ] || [ "${#rules}" -gt "$remaining" ]; then
      printf 'OPEN DECISIONS: read current rules directly from %s.\n' "$file" || return 1
    else
      printf '\nCURRENT CAPTAIN RULES (%s):\n%s\nEND CURRENT CAPTAIN RULES\n' "$file" "$rules" || return 1
      remaining=$((remaining - ${#rules}))
    fi
  done
}

# Print the consolidated OPEN DECISIONS section: every still-open
# needs-decision/blocked, fleet-wide, folded from the durable status logs by
# fm-classify-lib.sh's status_open_decisions fold (via its cursor-backed
# scan_open_decisions_incremental wrapper) rather than from the annotations
# above, so a decision buried under later unrelated appends cannot be silently
# missed. Informational `note:` lines and pending-reply resolutions are not
# decisions; print_unread_status_section owns their one-shot surface. Runs on
# every drain - including the empty-queue fast path - because the decision can
# still be open even when nothing new is queued for
# its task this turn. The incremental wrapper bounds this scan's cost to bytes
# appended to each task's status log since the LAST drain, not that log's whole
# lifetime, while still never dropping an old buried decision (see
# fm-classify-lib.sh's "incremental (cursor-backed) open-decisions fold").
# Bounded and silent: prints nothing when no decision is open, which is the
# common case.
print_open_decisions_section() {
  local snapshot=${1:-} open task key verb note line item_bytes=220 global_bytes=4000
  local output='' used=0 shown=0 omitted=0 bytes has_decision=0

  if [ -n "$snapshot" ]; then
    open=$(scan_open_decisions_snapshot "$STATE" "$snapshot") || return 1
  else
    open=$(scan_open_decisions_incremental "$STATE") || return 1
  fi
  [ -n "$open" ] || return 0

  while IFS=$'\t' read -r task key verb note; do
    [ -n "$task" ] || continue
    [ "$verb" != needs-decision ] || has_decision=1
    line="$task"
    [ "$key" = default ] || line="$line [key=$key]"
    line="$line $verb: $note"
    # The shared cut counts the item's own characters; the trailing newline this
    # section's global budget also pays for is this caller's, so the per-item
    # allowance passed down is one short of the cap.
    fm_cap_line_var "$line" $((item_bytes - 1))
    line=$FM_LINE_CAP_LINE
    bytes=$(( ${#line} + 1 ))
    if [ $((used + bytes)) -gt "$global_bytes" ]; then
      omitted=$((omitted + 1))
      continue
    fi
    output="$output$line
"
    used=$((used + bytes))
    shown=$((shown + 1))
  done <<EOF
$open
EOF

  [ "$shown" -gt 0 ] || [ "$omitted" -gt 0 ] || return 0
  printf 'OPEN DECISIONS (still open, folded from the durable status logs - not just the latest line):\n' || return 1
  printf '%s' "$output" || return 1
  if [ "$omitted" -gt 0 ]; then
    printf 'OPEN DECISIONS: %d more omitted (byte cap)\n' "$omitted" || return 1
    printf 'OPEN DECISIONS: read omitted decisions in bin/fm-fleet-snapshot.sh --json under tasks[].hints.open_decisions before acknowledging.\n' || return 1
  fi
  # Answerer-closes hint, printed at exactly the moment an answer gets written:
  # the send that answers a listed decision also closes it, so closure never
  # depends on the busy worker writing a matching resolved line (contract:
  # bin/fm-send.sh header).
  printf 'OPEN DECISIONS: owner=firstmate for triage; a blocked or needs-decision status alone is not a human gate.\n' || return 1
  if [ "$has_decision" -eq 1 ]; then
    printf 'OPEN DECISIONS: before acknowledging this wake, compare each complete needs-decision with the global captain instructions, SUPERVISOR.md and the current home rules below. If a rule answers it, take the authorized action and answer with the rule and the key in this wake; otherwise follow the ordinary decision path. Read the durable status entry when the question is truncated.\n' || return 1
    print_open_decision_rules || return 1
  fi
  printf 'OPEN DECISIONS: assign the next action and its owner: execute an authorized technical step, make an owner decision, route a dependency to a named worker, or escalate a concrete human choice. Continue independent work; do not leave workers waiting on each other or invent a captain hold.\n' || return 1
  printf "OPEN DECISIONS: close one by answering it: bin/fm-send.sh <task> --resolve-key <key> '<answer>'\n" || return 1
}

# Print the RECORD DIVERGENCE section: every captain call whose two records
# contradict each other - the status log says a key was resolved outright while
# the task held for the captain is still open. Nothing here closes anything; the
# section exists because posting the resolution alone reads as complete on the
# status side, so the durable record can keep saying the captain owes an answer
# with no warning at all. bin/fm-captain-hold.sh's `diverged` owns which pairs
# count and why; this prints what it reports.
#
# Bounded and silent like OPEN DECISIONS above: nothing prints when the two
# records agree, which is the common case. If tasks-axi is unavailable, the
# guard cannot read the structured record and stays silent. A guard failure
# never changes the drain's exit status - a supervision turn must still present
# its wakes when the backlog tool is having a bad day.
print_record_divergence_section() {
  local diverged task origin key title line shown=0 omitted=0 bound
  local output='' used=0 bytes item_bytes=220 global_bytes=2000

  # A non-positive bound is not a bound (bin/fm-timeout-lib.sh), so a bad
  # override falls back to the default rather than disabling the deadline.
  bound=${FM_DIVERGENCE_TIMEOUT:-20}
  case "$bound" in ''|*[!0-9]*|0) bound=20 ;; esac

  # Bounded, because this runs at the top of every supervision turn: a backlog
  # tool having a bad day must cost the drain a few seconds at worst, never the
  # presentation of the wakes it exists to deliver.
  diverged=$(fm_run_timed "$bound" "$SCRIPT_DIR/fm-captain-hold.sh" diverged 2>/dev/null) || return 0
  [ -n "$diverged" ] || return 0

  while IFS=$'\t' read -r task origin key title; do
    [ -n "$task" ] || continue
    line="$task [key=$key] reads resolved in $origin's status log but is still held for the captain"
    [ -z "$title" ] || line="$line: $title"
    fm_cap_line_var "$line" $((item_bytes - 1))
    line=$FM_LINE_CAP_LINE
    bytes=$(( ${#line} + 1 ))
    if [ $((used + bytes)) -gt "$global_bytes" ]; then
      omitted=$((omitted + 1))
      continue
    fi
    output="$output$line
"
    used=$((used + bytes))
    shown=$((shown + 1))
  done <<EOF
$diverged
EOF

  [ "$shown" -gt 0 ] || [ "$omitted" -gt 0 ] || return 0
  printf 'RECORD DIVERGENCE (answered in the status log, still held in the backlog - nothing was closed automatically):\n' || return 1
  printf '%s' "$output" || return 1
  if [ "$omitted" -gt 0 ]; then
    printf 'RECORD DIVERGENCE: %d more omitted (byte cap)\n' "$omitted" || return 1
  fi
  # Both directions, deliberately. The status resolution is not proof the
  # captain ruled: a call can dissolve, or turn out to have been a question of
  # fact. Reconcile with what actually happened - never by closing on the
  # strength of this line.
  printf 'RECORD DIVERGENCE: reconcile each one - record the captain'"'"'s own words with bin/fm-captain-hold.sh answer <task> --decision-file <path>, or re-open the status decision when that resolution was not the captain'"'"'s word.\n' || return 1
}

# Print BRANCH OUTCOMES: what the supervision host's session recorded since
# main last drained (docs/supervision-host.md "Captain outcomes"). Off Pi this
# presentation is what the Pi branch's transcript entries are. It runs only for
# main, only where fm_supervision_host_outcomes_drained holds (the Pi branch
# extension owns this path on Pi), and never while an away record exists,
# because those outcomes wait for the return; quiet mode's record is a present
# captain (bin/fm-afk-contract.sh AWAY OR QUIET). Bounded, and silent when
# nothing is new or unprocessed.
#   - Captain outcomes come first and never wait behind routine ones. Every
#     unprocessed captain row is presented on every drain until main
#     acknowledges it, collapsed to one line per task: the task's newest
#     presented summary, naming how many unprocessed captain outcomes it
#     carries, with tasks in order of their oldest unprocessed row. The byte
#     cap presents only the oldest contiguous run of captain rows and counts
#     the newer ones it holds back, so the printed bin/fm-branch-outcome.sh
#     mark-processed target, the newest presented row, acknowledges exactly
#     what was presented and always at least the oldest row. An unprocessed
#     captain row is never adopted as processed, so a home that opts in
#     mid-session cannot lose its first captain outcome. Each line names how
#     long ago its row was recorded (the store's "recordedAgo"), because a row
#     main never acknowledged can come back long after its situation settled
#     (after a harness or posture switch, or an upgrade whose earlier
#     presenter never advanced the read cursor), and the section asks main to
#     check the task's current state first and reply to the captain only
#     about outcomes still open, as if settled ones had never been listed,
#     then acknowledge every presented outcome, settled and open alike.
#   - Visible routine outcomes are listed once, for awareness, the way the Pi
#     branch's routine notes reach main's transcript without a turn; silent
#     routine outcomes never appear. The newest visible rows that fit a byte
#     cap are listed, and older visible rows collapse into a count, since
#     bin/fm-branch-outcome.sh list keeps them all.
# Once the section is printed, the store's read cursor advances through every
# presented row, which is what lets mark-processed accept main's
# acknowledgement and keeps a routine row from repeating; a drain stopped
# before it prints leaves every row unread. The budgets count bytes. When jq is
# missing, the store cannot be read or projected, the section cannot be printed, or its read
# cursor cannot advance, the section says so on stderr and fails, and the drain exits
# nonzero after the rest of its presentation, so a caller such as the return
# (bin/fm-afk-return.sh) keeps its catch-up gated instead of clearing over
# outcomes a later drain would present again.
print_branch_outcomes_section() {
  local config rows through captain routine line seq task task_line target i
  local text='' used=0 shown=0 held=0 bytes item_bytes=600 captain_bytes=4000 routine_bytes=2000
  local routine_lines='' routine_count=0 routine_shown=0
  local -a captain_tasks=() captain_lines=() captain_line_bytes=()
  [ "$ACTOR" = main ] || return 0
  [ -s "$STATE/branch-outcomes.jsonl" ] || return 0
  config=${FM_CONFIG_OVERRIDE:-$FM_HOME/config}
  fm_supervision_host_outcomes_drained "$config" || return 0
  ! fm_afk_contract_away_present "$STATE" || return 0
  if ! command -v jq >/dev/null 2>&1; then
    printf 'BRANCH OUTCOMES SKIPPED: jq is not installed, so the outcome store cannot be presented; nothing was marked read, and these outcomes are presented once jq is back.\n' >&2
    return 1
  fi
  if ! rows=$("$SCRIPT_DIR/fm-branch-outcome.sh" present 2>/dev/null); then
    printf 'BRANCH OUTCOMES SKIPPED: the outcome store could not be read safely; repair it before relying on this section.\n' >&2
    return 1
  fi
  [ -n "$rows" ] || return 0
  if ! through=$(printf '%s\n' "$rows" | jq -s 'map(select(.unread) | .seq) | max // 0' 2>/dev/null) \
    || ! captain=$(printf '%s\n' "$rows" | jq -rs '
      map(select(.verdict == "captain")) | sort_by(.seq)
      | reduce .[] as $r ({count: {}, lines: []};
          .count[$r.task] += 1
          | .lines += ["\($r.seq)\t\($r.task)\t[seq \($r.seq)\(if .count[$r.task] > 1 then ", newest of \(.count[$r.task]) for this task" else "" end), recorded \($r.recordedAgo) ago] \($r.task): \($r.summary | gsub("[\t\n\r]"; " "))"])
      | .lines[]' 2>/dev/null) \
    || ! routine=$(printf '%s\n' "$rows" | jq -rs 'map(select(.unread and .verdict == "routine" and .silent != true)) | sort_by(.seq) | reverse | .[]
      | "[seq \(.seq)] \(.task): \(.summary | gsub("[\t\n\r]"; " "))"' 2>/dev/null) \
    || case "$through" in ''|*[!0-9]*) true ;; *) false ;; esac; then
    printf 'BRANCH OUTCOMES SKIPPED: the outcome store could not be projected safely; nothing was marked read, so these outcomes are presented again on the next drain.\n' >&2
    return 1
  fi

  target=0
  while IFS=$'\t' read -r seq task task_line; do
    case "$seq" in ''|*[!0-9]*) continue ;; esac
    if [ "$held" -gt 0 ]; then
      held=$((held + 1))
      continue
    fi
    cap_outcome_line "$task_line" $((item_bytes - 1))
    i=0
    while [ "$i" -lt "$shown" ] && [ "${captain_tasks[$i]}" != "$task" ]; do i=$((i + 1)); done
    bytes=$(( used + OUTCOME_LINE_BYTES + 1 ))
    [ "$i" -eq "$shown" ] || bytes=$(( bytes - captain_line_bytes[i] - 1 ))
    if [ "$bytes" -gt "$captain_bytes" ]; then
      held=1
      continue
    fi
    captain_tasks[i]=$task
    captain_lines[i]=$OUTCOME_LINE
    captain_line_bytes[i]=$OUTCOME_LINE_BYTES
    [ "$i" -lt "$shown" ] || shown=$((shown + 1))
    used=$bytes
    target=$seq
  done <<ROWS
$captain
ROWS
  if [ "$shown" -gt 0 ]; then
    text="BRANCH OUTCOMES (captain outcomes the supervision session recorded for you, one line per task, oldest first; each says what was true when it was recorded, so check the task's current state first, including its still-open decisions listed above under OPEN DECISIONS, and sort them into still open and already settled, such as a decision since answered, a PR since merged, or a task since finished - process the still-open ones as firstmate: tell the captain, land or merge what is ready, answer or escalate a decision, or act on a blocker; your reply to the captain covers only those, as if the settled ones had never been listed, and a settled one needs only the acknowledgement):
"
    for line in "${captain_lines[@]}"; do
      text="$text$line
"
    done
    [ "$held" -eq 0 ] || text="${text}BRANCH OUTCOMES: $held newer captain outcome(s) are held back (byte cap); they follow on the next drain once these are acknowledged
"
    text="${text}BRANCH OUTCOMES: after processing them run bin/fm-branch-outcome.sh mark-processed --through $target; until then every drain presents them again
"
  fi

  used=0
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    routine_count=$((routine_count + 1))
  done <<ROWS
$routine
ROWS
  # Newest first against the cap, printed oldest first.
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    cap_outcome_line "$line" $((item_bytes - 1))
    bytes=$(( OUTCOME_LINE_BYTES + 1 ))
    [ $((used + bytes)) -le "$routine_bytes" ] || break
    routine_lines="$OUTCOME_LINE
$routine_lines"
    used=$((used + bytes))
    routine_shown=$((routine_shown + 1))
  done <<ROWS
$routine
ROWS
  if [ "$routine_count" -gt 0 ]; then
    text="${text}BRANCH OUTCOMES, ROUTINE (handled by the supervision session since your last drain; for your awareness, nothing to acknowledge):
"
    [ "$routine_shown" -eq "$routine_count" ] || text="${text}($((routine_count - routine_shown)) earlier routine outcome(s) not shown; bin/fm-branch-outcome.sh list keeps them)
"
    text="$text$routine_lines"
  fi
  if [ -n "$text" ]; then
    printf '%s' "$text" || return 1
  fi
  [ "$through" -gt 0 ] || return 0
  if ! "$SCRIPT_DIR/fm-branch-outcome.sh" mark-read --through "$through" >/dev/null 2>&1; then
    printf 'BRANCH OUTCOMES: the store could not record this presentation, so these outcomes are presented again on the next drain and an acknowledgement above is refused until then.\n' >&2
    return 1
  fi
}

# BRANCH OUTCOMES' per-item cut: the shared digest marker in place of the
# tail once the line passes <max> bytes, cut bytewise whatever the caller's
# locale and backed off to the last whole UTF-8 character, so a multibyte
# summary keeps the section inside its byte budgets and stays valid text. Sets
# OUTCOME_LINE and OUTCOME_LINE_BYTES.
cap_outcome_line() {  # <line> <max-bytes>
  local LC_ALL=C line=$1 max=$2 keep body tail rest need
  if [ "${#line}" -le "$max" ]; then
    OUTCOME_LINE=$line
    OUTCOME_LINE_BYTES=${#line}
    return 0
  fi
  keep=$((max - ${#FM_LINE_CAP_SUFFIX}))
  [ "$keep" -ge 0 ] || keep=0
  body=${line:0:keep}
  tail=${body##*[!$'\x80'-$'\xbf']}
  rest=${body%"$tail"}
  case "${rest: -1}" in
    [$'\xc0'-$'\xdf']) need=1 ;;
    [$'\xe0'-$'\xef']) need=2 ;;
    [$'\xf0'-$'\xf7']) need=3 ;;
    *) need=0 ;;
  esac
  [ "${#tail}" -ge "$need" ] || body=${rest%?}
  OUTCOME_LINE=$body$FM_LINE_CAP_SUFFIX
  OUTCOME_LINE_BYTES=${#OUTCOME_LINE}
}

# Bind the appendix memo to the verified native receiver's live lock owner:
# harness, pid and process identity. Any of them changing makes the memo stale.
status_appendix_bind_owner() {
  local identity session=''
  STATUS_APPENDIX_OWNER=
  [ -n "$1" ] && [ -n "$2" ] || return 0
  identity=$(fm_pid_identity "$2" 2>/dev/null) && [ -n "$identity" ] || return 0
  if [ -e "$STATE/.lock-session" ] || [ -L "$STATE/.lock-session" ]; then
    session=$(fm_session_lock_recorded_session_id "$STATE") || return 0
    [[ "$session" =~ ^[A-Za-z0-9._:-]{1,256}$ ]] || return 0
  fi
  STATUS_APPENDIX_OWNER="$1"$'\t'"$2"$'\t'"$identity"$'\t'"$session"
}

status_appendix_digest() {  # <file>...
  python3 -I -c '
import hashlib, os, sys
digest = hashlib.sha256(b"fm-status-appendix-v1\0" + os.fsencode(sys.argv[1]) + b"\0")
for path in sys.argv[2:]:
    with open(path, "rb") as source:
        for part in iter(lambda: source.read(65536), b""):
            digest.update(part)
print(digest.hexdigest())
' "$STATUS_APPENDIX_OWNER" "$@"
}

# Print the prepared appendix files. For a bound owner, an appendix whose
# digest matches the one last printed to that owner becomes one line with the
# explicit full route; otherwise the bytes are printed and, once they reach
# stdout, recorded as shown. A memo that cannot be read or written only costs
# a full repeat on the next drain.
emit_status_appendix() {  # <file>...
  local digest='' seen='' file content=0 tmp
  for file in "$@"; do [ ! -s "$file" ] || content=1; done
  if [ "$content" -eq 0 ]; then
    # An empty or entirely deferred set ends the previous presentation.
    # The same bytes can become a new question after a release or reopen.
    if [ -n "$STATUS_APPENDIX_OWNER" ] && [ -f "$STATUS_APPENDIX_MEMO" ] && [ ! -L "$STATUS_APPENDIX_MEMO" ]; then
      rm -f -- "$STATUS_APPENDIX_MEMO" || :
    fi
    return 0
  fi
  if [ -n "$STATUS_APPENDIX_OWNER" ]; then
    digest=$(status_appendix_digest "$@" 2>/dev/null) || digest=''
  fi
  if [ -n "$digest" ] && [ "$FULL_PRESENTATION" = 0 ] && [ -f "$STATUS_APPENDIX_MEMO" ] &&
    [ ! -L "$STATUS_APPENDIX_MEMO" ] && IFS= read -r seen < "$STATUS_APPENDIX_MEMO" &&
    [ "$seen" = "$digest" ]; then
    printf 'FLEET STATUS APPENDIX: unchanged for this primary. Inspect with bin/fm-wake-drain.sh --full.\n'
    return
  fi
  command cat "$@" || return 1
  [ -n "$digest" ] || return 0
  # The drain's swept scratch prefix retires a leftover from a crash here.
  tmp=$(mktemp "$STATE/.status-presentation.prepared.$$.XXXXXX" 2>/dev/null) || return 0
  if printf '%s\n' "$digest" > "$tmp" && _fm_atomic_replace "$tmp" "$STATUS_APPENDIX_MEMO"; then
    return 0
  fi
  rm -f -- "$tmp" || :
}

print_status_sections() {
  local snapshot=${1:-} fully_presented=${2:-} progress prepared progress_obligations unknown
  # Progress lines lead the appendix and are printed even when a later
  # section fails; the sections print only once all of them are prepared.
  if ! progress=$(mktemp "$STATE/.status-presentation.prepared.$$.XXXXXX"); then
    printf 'STATUS PRESENTATION INCOMPLETE: a scratch file could not be created in %s.\n' "$STATE"
    return 1
  fi
  fm_diag_step status-presentation progress-check
  progress_obligations=$(FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-tasks-axi.sh" progress-check 2>/dev/null) || progress_obligations='progress reader unavailable; retry the existing owner read'
  if ! {
    if [ -n "$progress_obligations" ]; then
      printf 'PROGRESS RECONCILIATION (firstmate-owned; ask the worker for a truthful checkpoint, including unchanged steps; do not infer completion):\n%s\n' "$progress_obligations"
    fi
    for unknown in "$STATE"/.progress-unknown-*; do
      [ -f "$unknown" ] || continue
      if [ "$FULL_PRESENTATION" != full ] && fm_notice_deferred_record "${unknown##*/.progress-unknown-}"; then continue; fi
      printf 'DELIVERABLE PROGRESS UNKNOWN: %s has no usable deliverable declaration.\n' "${unknown##*/.progress-unknown-}"
    done
  } > "$progress"; then
    command cat "$progress" 2>/dev/null || true
    rm -f -- "$progress"
    return 1
  fi
  if [ -z "$snapshot" ]; then
    if ! snapshot=$(status_presentation_snapshot "$STATE"); then
      emit_status_appendix "$progress" || true
      rm -f -- "$progress"
      return 1
    fi
  fi
  if [ -z "$snapshot" ]; then
    emit_status_appendix "$progress" || { rm -f -- "$progress"; return 1; }
    rm -f -- "$progress"
    return 0
  fi
  fm_diag_step status-presentation scan
  if ! status_scan_presented_snapshot "$STATE" "$snapshot" "$fully_presented" ||
    ! prepared=$(mktemp "$STATE/.status-presentation.prepared.$$.XXXXXX"); then
    emit_status_appendix "$progress" || true
    rm -f -- "$progress"
    return 1
  fi
  if ! {
    fm_diag_step status-presentation outcome-backstop
    print_status_outcome_backstop_section "$snapshot" \
      && fm_diag_step status-presentation open-decisions \
      && print_open_decisions_section "$snapshot" \
      && fm_diag_step status-presentation record-divergence \
      && print_record_divergence_section
  } > "$prepared"; then
    emit_status_appendix "$progress" || true
    rm -f -- "$progress" "$prepared"
    return 1
  fi
  # Prepare every section before presentation, but do not commit its receipt
  # until the prepared bytes reach stdout. If the consumer closes or fails,
  # leave the receipt behind so the next drain can recover the presentation.
  # An unchanged appendix the same native owner already received commits the
  # same receipt its earlier presentation would have.
  fm_diag_step status-presentation commit
  if ! print_unread_status_section "$STATUS_SCAN_UNREAD" || ! emit_status_appendix "$progress" "$prepared"; then
    rm -f -- "$progress" "$prepared"
    return 1
  fi
  if ! status_commit_presentation_snapshot "$STATE" "$STATUS_SCAN_ACKNOWLEDGED"; then
    rm -f -- "$progress" "$prepared"
    return 1
  fi
  rm -f -- "$progress" "$prepared"
}

# Include the status behind a signal on the same line as its sequence.
# Keep original snapshots in the queue. Legacy rows get the same bounded
# preview as native delivery and cannot rewind a classified log.
print_wake_rows() { # <actor-view>
  local rows=$1 epoch seq kind key payload status_text task meta branch project head
  local LC_ALL=C
  while IFS="$(printf '\t')" read -r epoch seq kind key payload status_text; do
    printf 'WAKE_ACK_REQUIRED: after handling all notices and reconciling sections run bin/fm-wake-drain.sh --ack %s --recovery-generation %s\n' "$seq" "${RECOVERY_MARKER_TOKEN##*:}" >&2 || return 1
    if [[ "$kind:$key" =~ ^check:(ready-work:primary:result:([A-Za-z0-9._-]+)):([a-f0-9]{40}|[a-f0-9]{64})$ ]]; then
      # The queued SHA identifies the notification, not the current candidate.
      key=${BASH_REMATCH[1]} task=${BASH_REMATCH[2]}
      meta="$STATE/$task.meta"
      # shellcheck source=/dev/null # Canonical lint root.
      declare -F fm_meta_get >/dev/null || . "$SCRIPT_DIR/fm-backend.sh"
      fm_meta_get "$meta" branch branch
      branch=${branch:-fm/$task}
      fm_meta_get "$meta" project project
      if [ -n "$project" ] && head=$(git -C "$project" show-ref --verify --hash "refs/heads/$branch" 2>/dev/null); then
        payload="$payload. Current branch $branch at $head."
      else
        payload="$payload. Current branch head unavailable. Verify the task branch before acting."
      fi
    fi
    if [ "$kind" = signal ] && [ "${#status_text}" -gt 2048 ] && fm_wake_status_key_map "$key"; then
      status_text="Prior status snapshot omitted. Inspect state/$FM_WAKE_STATUS_KEY."
    elif [ -n "$status_text" ]; then
      status_text="status at enqueue: $status_text"
    elif [ "$kind" = signal ] && fm_wake_status_key_map "$key"; then
      if status_text=$(fm_wake_status_preview "$STATE/$FM_WAKE_STATUS_KEY") && [ -n "$status_text" ]; then
        status_text="unclassified status (not necessarily the triggering event): $status_text"
      else
        status_text="status unavailable or empty"
      fi
    fi
    if [ -n "$status_text" ]; then
      printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$epoch" "$seq" "$kind" "$key" "$payload" "$status_text" || return 1
    else
      printf '%s\t%s\t%s\t%s\t%s\n' "$epoch" "$seq" "$kind" "$key" "$payload" || return 1
    fi
  done < "$rows"
}

print_status_presentation() {  # [<deduped-raw-rows>]
  local active='' record deferred=0
  # shellcheck disable=SC2034 # One operator snapshot per presentation.
  local fm_notice_scope='' fm_task_notice_paused_seen=' '
  local rows=${1:-} lock="$STATE/.status-presentation-lock" snapshot annotation_manifest fully_presented='' rc=0
  local lock_rc holder_pid
  # Runs in a subshell: time its parts under their own operation, leaving the
  # caller's status-presentation stage to the caller.
  FM_DIAG_STEP=
  fm_diag_step status-presentation lock
  if fm_lock_acquire_wait_bounded "$lock" "$PRESENTATION_LOCK_TIMEOUT"; then
    :
  else
    lock_rc=$?
    if [ "$lock_rc" -eq 124 ]; then
      holder_pid=${FM_LOCK_HELD_PID:-unknown}
      printf 'STATUS PRESENTATION SKIPPED: lock remains held by live pid %s after %ss; retry on the next drain.\n' \
        "$holder_pid" "$PRESENTATION_LOCK_TIMEOUT"
    else
      printf 'wake drain: status presentation lock could not be acquired safely\n' >&2
    fi
    return 1
  fi
  fm_diag_step status-presentation snapshot
  snapshot=$(status_presentation_snapshot "$STATE") || {
    printf 'STATUS PRESENTATION INCOMPLETE: status snapshot could not be read.\n'
    rc=1
  }
  fm_diag_step status-presentation annotations
  if [ "$rc" -eq 0 ] && [ -n "$rows" ]; then
    fm_wake_print_annotations "$rows" "$snapshot" || rc=1
    if [ "$rc" -eq 0 ]; then
      annotation_manifest=$(fm_wake_annotation_manifest "$rows") || rc=1
      fully_presented=$(printf '%s\n' "$annotation_manifest" | awk -F '\t' '$2 == "direct" { sub(/\.status$/, "", $1); print $1 }') || rc=1
    fi
  fi
  # Narrow the snapshot before folding decisions or advancing cursors.
  # Resuming an excluded task must still return its unread status.
  if [ "$rc" -eq 0 ] && [ -n "$snapshot" ] && [ "$FULL_PRESENTATION" != full ] &&
    { [ "$FULL_PRESENTATION" = startup ] || [ -n "$STATUS_APPENDIX_OWNER" ]; }; then
    while IFS= read -r record; do
      if fm_notice_deferred_record "${record%%$'\t'*}"; then
        deferred=$((deferred + 1))
      else
        active+="$record"$'\n'
      fi
    done <<< "$snapshot"
    if [ "$deferred" -gt 0 ]; then
      printf 'Deferred status records: %s. Inspect with bin/fm-wake-drain.sh --full.\n' "$deferred"
      snapshot=${active%$'\n'}
    fi
  fi
  if [ "$rc" -eq 0 ]; then
    if [ -n "$snapshot" ]; then
      print_status_sections "$snapshot" "$fully_presented" || rc=1
    else
      emit_status_appendix
    fi
  fi
  fm_diag_step status-presentation ''
  fm_lock_release "$lock"
  return "$rc"
}

# shellcheck disable=SC2317,SC2329 # Invoked by trap handlers below.
cleanup() {
  local status=$?
  fm_diag_step wake-drain ''
  [ -z "$DRAIN_TMP" ] || rm -f -- "$DRAIN_TMP" 2>/dev/null || true
  [ -z "$DRAIN_VIEW_TMP" ] || rm -f -- "$DRAIN_VIEW_TMP" 2>/dev/null || true
  [ -z "$DRAIN_READY_TMP" ] || rm -f -- "$DRAIN_READY_TMP" 2>/dev/null || true
  if [ "$DRAIN_LOCK_HELD" = true ]; then
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  fi
  exit "$status"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

refuse_retired_drain() {
  if compgen -G "$STATE/.lock-retired.*" >/dev/null; then
    _fm_wake_require_session_lock
    if fm_session_lock_retired "$STATE" >/dev/null; then
      echo 'wake drain: this outgoing session transferred authority to its successor' >&2
      exit 1
    fi
  fi
}
refuse_retired_drain

bind_transfer_ack() {
  FM_TRANSFER_ACK_FILE=''
  if [ "$ACTOR" != main ] || ! compgen -G "$STATE/.lock-retired.*" >/dev/null; then
    return 0
  fi
  # shellcheck source=bin/fm-lock-transfer-ack-lib.sh
  . "$SCRIPT_DIR/fm-lock-transfer-ack-lib.sh"
  local owner
  if IFS= read -r owner < "$STATE/.lock" &&
    fm_session_lock_owned_by_self "$STATE" &&
    fm_transfer_ack_record "$STATE" "$owner"; then
    { fm_transfer_ack_recover "$FM_WAKE_QUEUE" && fm_transfer_ack_settle "$FM_WAKE_QUEUE"; } || {
      echo 'wake drain: could not record the relay acknowledgement for the successor' >&2
      return 1
    }
    return 0
  fi
  FM_TRANSFER_ACK_FILE=''
}

# A tool-result read can still show auxiliary status information for the main
# session. A registered native receiver exclusively presents and retires its
# queue rows. Apply this to every caller, including startup and a relay.
defer_to_native_receiver() {
  local receiver=0 FM_HARNESS_NAME='' FM_LOCK_INSPECT_PID=''
  fm_wake_drain_uses_hook "$ACTOR" || receiver=$?
  [ "$receiver" -ne 1 ] || return 0
  # Capture the proof from this inspection before any nested lock reads.
  [ "$receiver" -ne 0 ] || status_appendix_bind_owner "$FM_HARNESS_NAME" "$FM_LOCK_INSPECT_PID"
  if [ -n "$SCOPE_MODE$ACK_SEQUENCE" ]; then
    if [ "$receiver" -eq 0 ]; then
      printf 'wake drain: this primary requires a native hook receipt for queued wakes\n' >&2
    else
      printf 'wake drain: primary receiver is unverified; queued wakes are preserved\n' >&2
    fi
    exit 1
  fi
  if [ "$DRAIN_LOCK_HELD" = true ]; then
    if [ ! -s "$FM_WAKE_QUEUE" ]; then
      bind_transfer_ack || exit 1
      [ -z "$FM_TRANSFER_ACK_FILE" ] || fm_transfer_ack_drain /dev/null || exit 1
    fi
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    DRAIN_LOCK_HELD=false
  fi
  if [ "$FM_WAKE_QUOTA_MODE" = notice ]; then
    print_quota_floor
    exit $?
  fi
  if [ -s "$FM_WAKE_QUEUE" ]; then
    if [ "$receiver" -eq 0 ]; then
      printf 'Queued wakes remain pending for the primary native receiver. It presents and acknowledges them; this drain changed no queued row.\n'
    else
      printf 'Queued wakes remain pending until the primary receiver can be verified.\n'
    fi
  fi
  print_status_presentation || true
  print_branch_outcomes_section || BRANCH_OUTCOMES_RC=1
  assert_watcher_liveness
  exit "$BRANCH_OUTCOMES_RC"
}

begin_wake_handling_locked() {
  fm_recovery_marker_snapshot "$RECOVERY_MARKER" || true
  RECOVERY_MARKER_TOKEN=$FM_RECOVERY_MARKER_TOKEN
  if [ -z "$RECOVERY_MARKER_TOKEN" ]; then
    if [ -e "$RECOVERY_MARKER" ] || [ -L "$RECOVERY_MARKER" ]; then
      echo "wake drain: durable wakes have invalid recovery state" >&2
      return 1
    fi
    fm_recovery_marker_publish "$RECOVERY_MARKER" downtime || {
      echo "wake drain: legacy durable wakes could not be adopted safely" >&2
      return 1
    }
  elif [ "${RECOVERY_MARKER_TOKEN%%:*}" = acked ]; then
    fm_recovery_marker_publish "$RECOVERY_MARKER" downtime || {
      echo "wake drain: durable wakes could not enter a fresh recovery generation" >&2
      return 1
    }
  fi
  fm_recovery_marker_begin_handling "$RECOVERY_MARKER" || {
    echo "wake drain: durable wakes could not begin handling safely" >&2
    return 1
  }
  RECOVERY_MARKER_TOKEN=$FM_RECOVERY_MARKER_TOKEN
}

# Verify only the named row and its ownership. A scoped operation leaves
# maintenance of other notices, stale grants and status cursors to normal drain.
read_scoped_row_locked() {
  local epoch seq kind key payload digest
  if { [ -e "$ELIGIBLE_ROWS_FILE" ] || [ -L "$ELIGIBLE_ROWS_FILE" ]; } &&
    fm_wake_branch_owner_matches "$ELIGIBLE_OWNER_FILE"; then
    if ! rows_file_valid "$ELIGIBLE_ROWS_FILE" || grep -qxF "$SCOPE_SEQUENCE" "$ELIGIBLE_ROWS_FILE"; then
      echo 'wake drain: explicit row scope conflicts with a live branch grant' >&2
      return 1
    fi
  fi
  if { [ -e "$MAIN_ROWS_FILE" ] || [ -L "$MAIN_ROWS_FILE" ]; } && ! rows_file_valid "$MAIN_ROWS_FILE"; then
    echo 'wake drain: main has an invalid presented-row claim' >&2
    return 1
  fi
  if [ -z "$DRAIN_VIEW_TMP" ]; then
    DRAIN_VIEW_TMP=$(mktemp "$STATE/.wake-queue.actor-view.XXXXXX") || return 1
  fi
  digest=$(python3 "$SCRIPT_DIR/fm-wake-scope.py" select "$FM_WAKE_QUEUE" "$SCOPE_SEQUENCE" "$DRAIN_VIEW_TMP" \
    "$SCOPE_KIND" "$SCOPE_KEY" "$SCOPE_FINGERPRINT") || return 1
  IFS=$'\t' read -r epoch seq kind key payload < "$DRAIN_VIEW_TMP" || return 1
  fm_wake_quota_row_allowed "$FM_WAKE_QUOTA_MODE" "$kind" "$key" || return 1
  if ! fm_wake_notice_presentable "$kind" "$key" "$payload" "$SCOPE_MODE" "$epoch" "$seq"; then
    echo 'wake drain: the selected row is paused or retired' >&2
    return 1
  fi
  SCOPE_FINGERPRINT=$digest
}

write_scoped_presentations_locked() { # [<successfully presented receipt>]
  if [ -L "$SCOPED_PRESENTATIONS" ] || { [ -e "$SCOPED_PRESENTATIONS" ] && [ ! -f "$SCOPED_PRESENTATIONS" ]; }; then
    echo 'wake drain: scoped presentation receipts are unsafe' >&2
    return 1
  fi
  DRAIN_TMP=$(mktemp "$STATE/.wake-queue.actor-view.XXXXXX") || return 1
  awk -F '\t' -v old="$SCOPED_PRESENTATIONS" -v seq="$SCOPE_SEQUENCE" -v receipt="${1:-}" '
    NF >= 5 && $2 ~ /^[0-9]+$/ { queued["s" $2]=1 }
    END {
      while ((getline line < old) > 0) {
        split(line, fields, " ")
        if ("s" fields[1] != "s" seq && ("s" fields[1]) in queued) print line
      }
      if (receipt != "") print receipt
    }
  ' "$FM_WAKE_QUEUE" > "$DRAIN_TMP" || return 1
  write_rows_file_locked "$SCOPED_PRESENTATIONS" "$DRAIN_TMP" || return 1
  DRAIN_TMP=
}

require_scoped_ack_locked() {
  if [ ! -f "$SCOPED_PRESENTATIONS" ] || [ -L "$SCOPED_PRESENTATIONS" ] ||
    ! grep -qxF "$SCOPE_SEQUENCE $SCOPE_FINGERPRINT $ACK_GENERATION" "$SCOPED_PRESENTATIONS" ||
    ! grep -qxF "$SCOPE_SEQUENCE" "$MAIN_ROWS_FILE"; then
    echo 'wake drain: no matching scoped presentation for this acknowledgement' >&2
    return 1
  fi
  bind_transfer_ack || return 1
  # After a committed queue rename, only the original scoped presentation
  # and the sequences discharged by the native proof can finish the retry.
  if [ -n "$FM_TRANSFER_ACK_FILE" ] && fm_transfer_ack_recovered_row "$SCOPE_SEQUENCE"; then
    consume_actor_rows_locked "$MAIN_ROWS_FILE" "$SCOPE_SEQUENCE" || return 1
    write_scoped_presentations_locked || return 1
    [ -s "$FM_WAKE_QUEUE" ] || rm -f -- "$PRESENTED_FILE"
    exit 0
  fi
  read_scoped_row_locked
}


print_quota_floor() {
  local language=${FM_LANGUAGE:-}
  if [ -z "$language" ]; then
    { IFS= read -r language < "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/language"; } 2>/dev/null || :
  fi
  fm_quota_floor_notice_text "$FM_CODEX_WEEKLY_BALANCE" "$language"
  printf '\n'
}

select_quota_notice_locked() {
  local grant='' epoch seq kind key payload
  [ -f "$FM_WAKE_QUEUE" ] || return 1
  if fm_wake_branch_grant_live "$ELIGIBLE_ROWS_FILE" "$ELIGIBLE_OWNER_FILE"; then
    grant=$ELIGIBLE_ROWS_FILE
  fi
  while IFS=$'\t' read -r epoch seq kind key payload; do
    fm_wake_quota_row_allowed "$FM_WAKE_QUOTA_MODE" "$kind" "$key" || continue
    SCOPE_MODE=select SCOPE_SEQUENCE=$seq SCOPE_KIND=$kind SCOPE_KEY=$key
    return 0
  done < <(_fm_wake_filter_pending_rows main "$grant" '' < "$FM_WAKE_QUEUE")
  return 1
}

FM_WAKE_QUOTA_MODE=all
if [ -z "$ACK_SEQUENCE" ]; then fm_wake_quota_mode "$ACTOR"; fi

# The main drain advances safe pauses and queued resumes before taking the wake
# queue lock. Snapshot and acknowledgement paths remain observation-only.
if [ -n "$SCOPE_MODE$ACK_SEQUENCE" ]; then defer_to_native_receiver; fi
if [ "$ACTOR" = main ] && [ "$FM_WAKE_QUOTA_MODE" = all ] &&
  [ -z "$SCOPE_MODE$ACK_SEQUENCE" ] && [ -d "${FM_DATA_OVERRIDE:-$FM_HOME/data}/work-requests" ]; then
  fm_diag_step wake-drain work-reconcile
  FM_HOME="$FM_HOME" bash "$SCRIPT_DIR/fm-tasks-axi.sh" work reconcile >/dev/null \
    || echo 'work reconciliation failed; inspect pause and resume requests' >&2
fi

fm_diag_step wake-drain queue-lock
if [ -n "$ACK_SEQUENCE" ]; then
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
elif fm_lock_acquire_wait_bounded "$FM_WAKE_QUEUE_LOCK" "$PRESENTATION_LOCK_TIMEOUT"; then
  :
else
  lock_rc=$?
  if [ "$lock_rc" -eq 124 ]; then
    printf 'WAKE DRAIN SKIPPED: queue lock remains held by live pid %s after %ss; retry on the next drain.\n' \
      "${FM_LOCK_HELD_PID:-unknown}" "$PRESENTATION_LOCK_TIMEOUT"
    [ -z "$SCOPE_MODE" ]
    exit "$?"
  fi
  printf 'wake drain: queue lock could not be acquired safely\n' >&2
  exit 1
fi
DRAIN_LOCK_HELD=true
fm_diag_step wake-drain retire-dead
refuse_retired_drain
if [ -z "$ACK_SEQUENCE" ]; then fm_wake_quota_mode "$ACTOR"; fi
defer_to_native_receiver
if [ "$FM_WAKE_QUOTA_MODE" = notice ] && [ -z "$SCOPE_MODE" ]; then
  if ! select_quota_notice_locked; then
    print_quota_floor
    exit $?
  fi
fi
# Every main drain sheds rows whose subject is gone. Scoped review, the only
# mode a home that needs it reaches, used to skip this, so dead rows piled up
# and were re-evaluated on every watcher poll. Malformed rows stay for review
# until an unscoped drain retires them below.
[ "$ACTOR" != main ] || [ "$FM_WAKE_QUOTA_MODE" = notice ] || retire_unconsumable_rows_locked dead-only
fm_diag_step wake-drain "${SCOPE_MODE:-claim}"
case "$SCOPE_MODE" in
  fingerprint-row)
    read_scoped_row_locked || exit 1
    printf '%s\n' "$SCOPE_FINGERPRINT"
    exit "$?"
    ;;
  select)
    read_scoped_row_locked || exit 1
    IFS=$'\t' read -r epoch seq _ < "$DRAIN_VIEW_TMP"
    fm_wake_clock_locked <(printf '%s-%s %s\n' "$epoch" "$seq" "$FM_WAKE_ROW_STATE") /dev/null || true
    begin_wake_handling_locked || exit 1
    # Bound the write while holding the queue lock: a branch grant or competing
    # acknowledgement cannot change the selected row before proof is recorded.
    fm_run_timed "$PRESENTATION_LOCK_TIMEOUT" cat "$DRAIN_VIEW_TMP" || exit "$?"
    PRESENTED_AT=$(date +%s) || PRESENTED_AT=''
    refuse_retired_drain
    SCOPE_GENERATION=${RECOVERY_MARKER_TOKEN##*:}
    claim_main_rows_locked "$DRAIN_VIEW_TMP" || exit 1
    write_scoped_presentations_locked "$SCOPE_SEQUENCE $SCOPE_FINGERPRINT $SCOPE_GENERATION" || exit 1
    bind_transfer_ack || exit 1
    [ -z "$FM_TRANSFER_ACK_FILE" ] || fm_transfer_ack_drain "$DRAIN_VIEW_TMP" || exit 1
    record_fallback_presentation "$PRESENTED_AT"
    rm -f -- "$DRAIN_VIEW_TMP" || exit 1
    DRAIN_VIEW_TMP=
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    DRAIN_LOCK_HELD=false
    if [ "$FM_WAKE_QUOTA_MODE" = all ]; then assert_watcher_liveness; fi
    printf 'WAKE_ACK_REQUIRED: after handling the selected row run bin/fm-wake-drain.sh --ack %s --recovery-generation %s --fingerprint %s\n' \
      "$SCOPE_SEQUENCE" "$SCOPE_GENERATION" "$SCOPE_FINGERPRINT" >&2
    exit "$?"
    ;;
  ack) require_scoped_ack_locked || exit 1 ;;
  *) bind_transfer_ack || exit 1 ;;
esac
if [ -z "$SCOPE_MODE" ]; then
  rotate_scratch_locked
  reclaim_stale_branch_grant_locked || exit 1
  [ "$ACTOR" != main ] || retire_unconsumable_rows_locked
  [ "$ACTOR" != branch ] || require_branch_eligible_rows || exit 1
fi

if [ -n "$ACK_SEQUENCE" ]; then
  if [ "$ACTOR" = branch ]; then
    # An away-posture or attended-host grant can name check-kind rows, so
    # retire inactive-outcome and notice receipts for the exact granted
    # sequences consumed. Otherwise reconciliation re-queues the fingerprint.
    # Pi's attended partition still excludes check rows.
    ACK_ROWS_FILE=$ELIGIBLE_ROWS_FILE
  else
    if { [ -e "$MAIN_ROWS_FILE" ] || [ -L "$MAIN_ROWS_FILE" ]; } \
      && ! rows_file_valid "$MAIN_ROWS_FILE"; then
      echo "wake drain: main acknowledgement has an invalid presented-row claim" >&2
      exit 1
    fi
    ACK_ROWS_FILE=$MAIN_ROWS_FILE
  fi
  ACK_FINGERPRINTS=$(inactive_outcome_fingerprints "$ACK_SEQUENCE" 'inactive-outcome:' "$ACK_ROWS_FILE") || exit 1
  ACK_NOTICE_FINGERPRINTS=$(inactive_outcome_fingerprints "$ACK_SEQUENCE" 'inactive-reconcile:' "$ACK_ROWS_FILE") || exit 1
  if [ -z "$SCOPE_MODE" ] || [ -n "$ACK_FINGERPRINTS$ACK_NOTICE_FINGERPRINTS" ]; then
    # These helpers can acquire the queue lock while saving their own records.
    # Drop any scoped snapshot first so it cannot be rotated by another drain.
    if [ -n "$DRAIN_VIEW_TMP" ]; then
      rm -f -- "$DRAIN_VIEW_TMP" || exit 1
      DRAIN_VIEW_TMP=
    fi
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    DRAIN_LOCK_HELD=false
    if ! acknowledge_inactive_outcomes acknowledge "$ACK_FINGERPRINTS" \
      || ! acknowledge_inactive_outcomes acknowledge-notice "$ACK_NOTICE_FINGERPRINTS"; then
      echo "wake drain: inactive outcome receipt could not be recorded safely" >&2
      exit 1
    fi
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
    DRAIN_LOCK_HELD=true
    refuse_retired_drain
    defer_to_native_receiver
    if [ -n "$SCOPE_MODE" ]; then
      require_scoped_ack_locked || exit 1
    else
      bind_transfer_ack || exit 1
    fi
  fi
  DRAIN_TMP=$(mktemp "$STATE/.wake-queue.ack.XXXXXX") || exit 1
  chmod 0600 "$DRAIN_TMP" || exit 1
  [ "$ACTOR" != branch ] || require_branch_eligible_rows || exit 1
  # Delete only the selected sequences that this actor owns.
  if [ "$SCOPE_MODE" = ack ]; then
    rm -f -- "$DRAIN_VIEW_TMP" || exit 1
    DRAIN_VIEW_TMP=
    python3 "$SCRIPT_DIR/fm-wake-scope.py" omit "$FM_WAKE_QUEUE" "$ACK_SEQUENCE" "$DRAIN_TMP" || exit 1
  else
    awk -F '\t' -v cutoff="$ACK_SEQUENCE" -v seqs="$ACK_ROWS_FILE" '
      BEGIN { while ((getline line < seqs) > 0) if (line ~ /^[0-9]+$/) owned[line]=1 }
      NF < 5 || $2 !~ /^[0-9]+$/ || !index("," cutoff ",", "," $2 ",") || !($2 in owned) { print }
    ' "$FM_WAKE_QUEUE" > "$DRAIN_TMP" || exit 1
  fi
  fm_wake_commit_ack_receipts "$ACK_SEQUENCE" "$ACK_ROWS_FILE" || {
    echo "wake drain: wake receipt could not be recorded safely" >&2
    exit 1
  }
  ACK_REMOVED=$(( $(awk 'END { print NR }' "$FM_WAKE_QUEUE") - $(awk 'END { print NR }' "$DRAIN_TMP") ))
  ACKED_ROWS=''
  if [ -n "$FM_TRANSFER_ACK_FILE" ] || [ "${FM_DIAGNOSTICS:-1}" != 0 ]; then
    ACKED_ROWS=$(awk 'FILENAME == ARGV[1] { kept[$0] = 1; next } !($0 in kept)' \
      "$DRAIN_TMP" "$FM_WAKE_QUEUE") || { [ -z "$FM_TRANSFER_ACK_FILE" ] || exit 1; }
  fi
  if [ -n "$FM_TRANSFER_ACK_FILE" ]; then
    ACKED_IDENTITIES=$(awk -F '\t' 'NF >= 5 {print $1 "-" $2}' <<< "$ACKED_ROWS") || exit 1
    fm_transfer_ack_stage "$ACKED_IDENTITIES" "$FM_WAKE_QUEUE" "$DRAIN_TMP" || {
      echo 'wake drain: could not prepare the relay acknowledgement for the successor' >&2
      exit 1
    }
  fi
  if [ ! -s "$DRAIN_TMP" ]; then
    fm_recovery_marker_ack "$RECOVERY_MARKER" "$ACK_GENERATION"
    RECOVERY_ACK_STATUS=$?
    case "$RECOVERY_ACK_STATUS" in
      0) ;;
      3) RECOVERY_ACK_MOVED=true ;;
      *)
        echo "wake drain: recovery episode could not be retired safely; re-run bin/fm-wake-drain.sh and use the new WAKE_ACK_REQUIRED command" >&2
        exit 1
        ;;
    esac
  else
    fm_recovery_marker_snapshot "$RECOVERY_MARKER" || exit 1
    RECOVERY_MARKER_TOKEN=$FM_RECOVERY_MARKER_TOKEN
    if [ "${RECOVERY_MARKER_TOKEN##*:}" != "$ACK_GENERATION" ]; then
      RECOVERY_ACK_MOVED=true
    fi
  fi
  if ! _fm_atomic_replace "$DRAIN_TMP" "$FM_WAKE_QUEUE"; then
    echo "wake drain: acknowledged wakes could not be consumed safely" >&2
    exit 1
  fi
  ACKNOWLEDGED_AT=$(date +%s) || ACKNOWLEDGED_AT=''
  DRAIN_TMP=
  fm_wake_pin_worker_offers_locked /dev/null || true
  if [ -n "$FM_TRANSFER_ACK_FILE" ]; then
    fm_transfer_ack_recover "$FM_WAKE_QUEUE" || {
      echo 'wake drain: could not record the relay acknowledgement for the successor' >&2
      exit 1
    }
  fi
  consume_actor_rows_locked "$ACK_ROWS_FILE" "$ACK_SEQUENCE" || exit 1
  [ -z "$SCOPE_MODE" ] || write_scoped_presentations_locked || exit 1
  ACK_DIAG_ROWS=$(fm_wake_ack_diagnostics_locked "$ACKNOWLEDGED_AT" <<< "$ACKED_ROWS") || ACK_DIAG_ROWS=''
  [ -s "$FM_WAKE_QUEUE" ] || rm -f -- "$PRESENTED_FILE" 2>/dev/null || true
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  DRAIN_LOCK_HELD=false
  fm_wake_emit_acknowledgements "$DIAG_ACTOR" "$ACK_DIAG_ROWS" "$ACKNOWLEDGED_AT"
  if [ "$ACK_REMOVED" -eq 0 ] && [ "$ACK_SEQUENCE" != 0 ]; then
    echo 'wake drain: no presented wake matched; drain again and handle the remaining notices' >&2
  elif [ "$RECOVERY_ACK_MOVED" = true ]; then
    printf 'wake drain: a newer recovery episode is pending; drain again\n' >&2
  fi
  exit 0
fi

if [ ! -s "$FM_WAKE_QUEUE" ]; then
  : > "$FM_WAKE_QUEUE"
  fm_wake_pin_worker_offers_locked /dev/null || true
  rm -f -- "$PRESENTED_FILE" 2>/dev/null || true
  [ -z "$FM_TRANSFER_ACK_FILE" ] || fm_transfer_ack_drain /dev/null || exit 1
  fm_recovery_marker_snapshot "$RECOVERY_MARKER" || true
  RECOVERY_MARKER_TOKEN=$FM_RECOVERY_MARKER_TOKEN
  case "$RECOVERY_MARKER_TOKEN" in
    pending:downtime:*|announced:downtime:*)
      fm_recovery_marker_begin_handling "$RECOVERY_MARKER" || {
        echo "wake drain: decision recovery could not begin handling safely" >&2
        exit 1
      }
      RECOVERY_MARKER_TOKEN=$FM_RECOVERY_MARKER_TOKEN
      RECOVERY_ACK_REQUIRED=true
      ;;
    pending:handling:*|announced:handling:*) RECOVERY_ACK_REQUIRED=true ;;
  esac
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  DRAIN_LOCK_HELD=false
  fm_diag_step wake-drain status-presentation
  (print_status_presentation) || true
  fm_diag_step wake-drain branch-outcomes
  print_branch_outcomes_section || BRANCH_OUTCOMES_RC=1
  fm_diag_step wake-drain liveness
  if [ "$RECOVERY_ACK_REQUIRED" = true ]; then
    printf 'WAKE_ACK_REQUIRED: after handling completes run bin/fm-wake-drain.sh --ack 0 --recovery-generation %s\n' "${RECOVERY_MARKER_TOKEN##*:}" >&2
  fi
  assert_watcher_liveness
  exit "$BRANCH_OUTCOMES_RC"
fi

DRAIN_READY_TMP=$(mktemp "$STATE/.wake-queue.actor-view.XXXXXX") || exit 1
# This snapshot outlives the lock during output. A concurrent drain can
# rotate abandoned queue scratch, so keep the snapshot in private temp space.
DRAIN_VIEW_TMP=$(mktemp "${TMPDIR:-/tmp}/fm-wake-drain.XXXXXX") || exit 1
if [ "${FM_DIAGNOSTICS:-1}" != 0 ]; then
  DRAIN_TMP=$(mktemp "$STATE/.wake-queue.actor-view.XXXXXX") || DRAIN_TMP=''
fi
fm_wake_print_presentable_notices "$FM_WAKE_QUEUE" "${DRAIN_TMP:-/dev/null}" > "$DRAIN_READY_TMP" || exit 1
if [ -n "$DRAIN_TMP" ]; then
  fm_wake_clock_locked "$DRAIN_TMP" /dev/null || true
  rm -f -- "$DRAIN_TMP" || true
  DRAIN_TMP=
fi
if [ "$ACTOR" = main ]; then
  if [ -e "$ELIGIBLE_ROWS_FILE" ] || [ -L "$ELIGIBLE_ROWS_FILE" ]; then
    require_branch_eligible_rows || exit 1
  fi
  fm_wake_filter_rows_locked "$DRAIN_READY_TMP" "$ELIGIBLE_ROWS_FILE" exclude > "$DRAIN_VIEW_TMP" || exit 1
else
  fm_wake_filter_rows_locked "$DRAIN_READY_TMP" "$ELIGIBLE_ROWS_FILE" include > "$DRAIN_VIEW_TMP" || exit 1
fi
# The existing two views also retain withheld rows for prior receipts. No
# worker-only scratch allocation may prevent delivery of independent rows.
fm_wake_pin_or_filter_worker_offers_locked "$DRAIN_VIEW_TMP" "$DRAIN_READY_TMP" fallback-swap || exit 1
DRAIN_HELD_VIEW=/dev/null
if [ "$FM_WAKE_WORKERS_WITHHELD" != 0 ]; then
  if [ "$ACTOR" = branch ]; then
    # The branch grant is owned externally and cannot be narrowed here.
    echo 'wake drain: branch grant cannot safely acknowledge the filtered batch' >&2
    exit 1
  fi
  DRAIN_HELD_VIEW=$DRAIN_VIEW_TMP
  # Keep the old claims authoritative until the output snapshot is complete.
  claim_main_rows_locked "$DRAIN_READY_TMP" "$DRAIN_HELD_VIEW" defer || exit 1
  cat "$DRAIN_READY_TMP" > "$DRAIN_VIEW_TMP" || exit 1
  write_rows_file_locked "$MAIN_ROWS_FILE" "$DRAIN_TMP" || exit 1
  DRAIN_TMP=
fi
if [ "$ACTOR" = main ]; then
  if [ "$FM_WAKE_WORKERS_WITHHELD" = 0 ]; then
    claim_main_rows_locked "$DRAIN_VIEW_TMP" || exit 1
  fi
  if [ ! -s "$MAIN_ROWS_FILE" ] && [ "$FM_WAKE_WORKERS_WITHHELD" = 0 ]; then
    print_branch_held_notice
    [ -z "$FM_TRANSFER_ACK_FILE" ] || fm_transfer_ack_drain /dev/null || exit 1
    fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    DRAIN_LOCK_HELD=false
    fm_diag_step wake-drain status-presentation
    (print_status_presentation) || true
    fm_diag_step wake-drain branch-outcomes
    print_branch_outcomes_section || BRANCH_OUTCOMES_RC=1
    fm_diag_step wake-drain liveness
    assert_watcher_liveness
    exit "$BRANCH_OUTCOMES_RC"
  fi
fi
begin_wake_handling_locked || exit 1
RAW_ROWS=$(fm_wake_print_deduped "$DRAIN_VIEW_TMP") || exit "$?"
[ -z "$FM_TRANSFER_ACK_FILE" ] || fm_transfer_ack_drain "$DRAIN_VIEW_TMP" || exit 1
case "${FM_WAKE_DRAIN_TEST_DELAY_BEFORE_COMMIT:-0}" in
  0) ;;
  ''|*[!0-9]*) ;;
  *) sleep "$FM_WAKE_DRAIN_TEST_DELAY_BEFORE_COMMIT" ;;
esac
fm_recovery_marker_snapshot "$RECOVERY_MARKER" || exit 1
RECOVERY_MARKER_TOKEN=$FM_RECOVERY_MARKER_TOKEN
case "$RECOVERY_MARKER_TOKEN" in
  pending:*|announced:*|acked:*) ;;
  *) echo "wake drain: durable wakes have no recovery generation" >&2; exit 1 ;;
esac
rm -f -- "$DRAIN_READY_TMP" || exit 1
DRAIN_READY_TMP=
fm_lock_release "$FM_WAKE_QUEUE_LOCK"
DRAIN_LOCK_HELD=false
fm_diag_step wake-drain print-rows
print_wake_rows "$DRAIN_VIEW_TMP" || exit "$?"
PRESENTED_AT=$(date +%s) || PRESENTED_AT=''
if [ "${FM_DIAGNOSTICS:-1}" != 0 ] && fm_lock_acquire_wait_bounded "$FM_WAKE_QUEUE_LOCK" "$PRESENTATION_LOCK_TIMEOUT"; then
  DRAIN_LOCK_HELD=true
  record_fallback_presentation "$PRESENTED_AT"
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  DRAIN_LOCK_HELD=false
fi
rm -f -- "$DRAIN_VIEW_TMP" || exit 1
DRAIN_VIEW_TMP=
fm_diag_step wake-drain status-presentation
(print_status_presentation "$RAW_ROWS") || true
fm_diag_step wake-drain branch-outcomes
print_branch_outcomes_section || BRANCH_OUTCOMES_RC=1
fm_diag_step wake-drain liveness
assert_watcher_liveness
printf 'WAKE_ACK_REQUIRED: after handling notices run bin/fm-wake-drain.sh --ack SEQUENCE --recovery-generation %s (use the second field of each handled notice; separate multiple sequences with commas).\n' "${RECOVERY_MARKER_TOKEN##*:}" >&2
exit "$BRANCH_OUTCOMES_RC"
