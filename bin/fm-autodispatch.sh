#!/usr/bin/env bash
# fm-autodispatch.sh - launch one ready, briefed ship or scout task by the same
# rules a manual dispatch follows, so lanes that are free never wait for the
# primary.
#
# Usage: fm-autodispatch.sh <task-id>
#        fm-autodispatch.sh --profile <task-id> [fallback-effort]
#        fm-autodispatch.sh --pause [--for <N>{m|h|d}] [--reason <text>]
#        fm-autodispatch.sh --resume | --status
#
# The general pause switch stops every automatic launch of this home until
# lifted: with --for it lifts itself after that long, without it only
# --resume lifts it. While paused, the watcher launches nothing, replays no
# deferred launch and reports no ready work waiting for a lane, and this script
# exits 77 for a task id; launching by hand is unaffected. Lowering
# config/lane-capacity is not a pause. bin/fm-autodispatch-pause-lib.sh owns the
# marker (state/.autodispatch-paused).
#
# The watcher calls this in `fm-tasks-axi.sh work continuations` order for a
# queued task with a brief and no spawn-deferred marker once capacity admits.
# The backlog's current `ready` view must still contain the task. It derives only what a
# person would read off the brief and the registry, in the same order:
#   1. repo      the backlog row's repo; its directory is projects/<repo>, else
#                the one existing absolute path in its data/projects.md line;
#   2. mode      the brief's "Delivery contract: mode=" line (ship briefs only;
#                a scout has none and launches with --scout; an installation
#                audit scout is left to the primary);
#   3. yolo      the project's registered posture (fm-project-mode.sh), off on
#                a gerrit or external forge, where fm-spawn.sh refuses it;
#   4. profile   when config/crew-dispatch.json declares categories, the rule
#                named by the brief's "Dispatch category:" line, only if it
#                has exactly one profile and no captain approval; without a
#                dispatch file the brief carries the primary's selected axes;
#   5. branch    --branch-prefix and --base-branch read back from the brief.
# --profile runs step 4 alone, for a task whose config/crew-dispatch.json
# exists: it prints the harness, model and effort on one line each, launches and
# records nothing, and exits 3 with the reason when it cannot select. The
# fallback effort applies when neither the rule nor the brief names one.
# fm-spawn.sh uses it to re-resolve a saved dispatch.
#
# Then it runs fm-spawn.sh, which still owns every admission, category and
# delivery check; a spawn that refuses reports its own error here.
#
# Exit: 77 automatic dispatch is paused (nothing was tried; no report is due),
#   0 launched (fm-spawn's line on stdout), 75 spawn deferred for capacity
#   (the watcher's deferral tick owns the saved invocation),
#   76 allocation lock held (marker records the lock; the watcher retries),
#   78 the row or order no longer admits this selection (select again),
#   3 not auto-launchable (reason on stderr; the primary decides as before),
#   any other nonzero: the spawn itself failed (its last line on stderr).
set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
PROJECTS="${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}"
export FM_HOME
# shellcheck source=bin/fm-autodispatch-pause-lib.sh
. "$SCRIPT_DIR/fm-autodispatch-pause-lib.sh"
pause_usage() { echo "usage: fm-autodispatch.sh --pause [--for <N>{m|h|d}] [--reason <text>] | --resume | --status" >&2; exit 2; }
case "${1:-}" in
  --pause)
    shift; span=; reason=
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --for) [ "$#" -ge 2 ] || pause_usage; span=$2; shift 2 ;;
        --reason) [ "$#" -ge 2 ] || pause_usage; reason=$2; shift 2 ;;
        *) pause_usage ;;
      esac
    done
    stop_at=0
    if [ -n "$span" ]; then
      case "$span" in
        [1-9]*[mhd]) n=${span%[mhd]}; unit=${span#"$n"} ;;
        *) echo "fm-autodispatch: --for takes a positive count and m, h or d (for example 90m)" >&2; exit 2 ;;
      esac
      case "$n" in *[!0-9]*) echo "fm-autodispatch: --for takes a positive count and m, h or d (for example 90m)" >&2; exit 2 ;; esac
      case "$unit" in m) mult=60 ;; h) mult=3600 ;; d) mult=86400 ;; esac
      stop_at=$(( $(date +%s) + n * mult ))
    fi
    reason=$(printf '%s' "$reason" | tr '\n' ' ' | cut -c1-200)
    mkdir -p "$STATE" || exit 1
    printf 'since=%s\nuntil=%s\nreason=%s\n' "$(date +%s)" "$stop_at" "$reason" > "$STATE/.autodispatch-paused.tmp" &&
      mv -f -- "$STATE/.autodispatch-paused.tmp" "$STATE/.autodispatch-paused" || exit 1
    fm_autodispatch_pause_describe "$STATE"; exit 0 ;;
  --resume) rm -f -- "$STATE/.autodispatch-paused" || exit 1; fm_autodispatch_pause_describe "$STATE"; exit 0 ;;
  --status) fm_autodispatch_pause_describe "$STATE"; exit 0 ;;
  --profile) [ "$#" -ge 2 ] || pause_usage; PROFILE_ONLY=1; FALLBACK_EFFORT=${3:-}; set -- "$2" ;;
  -*) pause_usage ;;
esac
PROFILE_ONLY=${PROFILE_ONLY:-0} FALLBACK_EFFORT=${FALLBACK_EFFORT:-}
ID=${1:?usage: fm-autodispatch.sh <task-id>}
BRIEF="$DATA/$ID/brief.md"

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-dispatch-wait-lib.sh
. "$SCRIPT_DIR/fm-dispatch-wait-lib.sh"
skip() { # <classification> <fact> <reason>
  local kind=$1 fact=$2 reason
  shift 2
  reason=$*
  [ -z "$NEED_LABELS" ] || reason="$reason; also needs $NEED_LABELS"
  [ "$PROFILE_ONLY" = 1 ] || fm_dispatch_wait_record "$ID" "$kind" "$fact" "$reason" || exit 1
  echo "not auto-launchable: $reason" >&2
  exit 3
}
# Inputs the primary still has to supply are reported together. Naming only
# the first sent the primary back once per missing line: on 9 Dec old briefs
# given their effort at 00:55 then waited on their model, repo and contract.
NEED_FACT='' NEED_REASON='' NEED_LABELS=''
need() { # <fact> <short label> <reason when it is the only one>
  if [ -z "$NEED_FACT" ]; then NEED_FACT=$1 NEED_REASON=$3; fi
  NEED_LABELS=${NEED_LABELS:+$NEED_LABELS, }$2
}
need_report() {
  local reason=$NEED_REASON
  [ -n "$NEED_FACT" ] || return 0
  case "$NEED_LABELS" in *', '*) reason="needs $NEED_LABELS" ;; esac
  NEED_LABELS=
  skip dependency "$NEED_FACT" "$reason"
}
tasks() { FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" bash "$SCRIPT_DIR/fm-tasks-axi.sh" "$@"; }

# shellcheck source=bin/fm-dispatch-matrix-lib.sh
. "$SCRIPT_DIR/fm-dispatch-matrix-lib.sh"
# Sets h, m and e to the profile the brief selects now.
select_profile() {
if [ -f "$CONFIG/crew-dispatch.json" ]; then
  category=$(sed -n 's/^Dispatch category: //p' "$BRIEF" | head -n 1)
  if [[ ! "$category" =~ ^[a-z0-9-]+$ ]]; then
    need intake-category "a 'Dispatch category:' line" 'brief needs a dispatch category'
    need_report
  fi
  # One line per approved profile in the rule's order, then the rationale
  # flag. An ordered list names only fully specified candidates.
  profiles=$(jq -r --arg c "$category" '
    (if $c == "default" and has("default") then [{use: .default}] else [.rules[]? | select(.category == $c)] end) as $r
    | ([$r[0].use?] | flatten) as $u
    | if ($c | test("^[a-z0-9-]+$")) and ($r | length) == 1 and ($r[0].approval // null) == null
        and ($u | length) > 0
        and all($u[]; type == "object" and (.harness // "") != "")
        and (($u | length) == 1 or all($u[]; (.model // "") | test("^[A-Za-z0-9._/-]+$")))
      then ($u[] | [.harness, (.model // ""), (.effort // "")] | join("|")),
        (if $r[0].reason_required == true then "rationale" else "-" end)
      else empty end' < <(fm_dispatch_matrix "$CONFIG" "$(fm_brief_dispatch_arm "$BRIEF")") 2>/dev/null) || skip internal profile-reader "could not read configured dispatch profiles"
  [ -n "$profiles" ] || skip permission dispatch-profile "dispatch category '$category' has no approved profile"
  rationale=${profiles##*$'\n'}
  profiles=${profiles%$'\n'*}
  [ "$rationale" != rationale ] || grep -Eq '^Dispatch rationale: *[^ ]' "$BRIEF" ||
    need intake-rationale "a 'Dispatch rationale:' line" "dispatch category '$category' requires a rationale; add a 'Dispatch rationale: <why>' line to its brief"
  profile=${profiles%%$'\n'*}
  # An ordered list is the captain's preference: take its first candidate
  # quota-axi does not report exhausted, or the first when quota is unknown.
  # On 9 Dec every critical-planning task, an ordered pair of models, waited
  # for a primary to pick by hand, and the remote host has no quota-axi at all.
  # Missing brief inputs are the primary's to supply now; quota waits after.
  if [ -z "$NEED_FACT" ] && [ "$profile" != "$profiles" ] && command -v quota-axi >/dev/null 2>&1 && _fm_wake_require_timeout &&
    snapshot=$(fm_run_timed 5 quota-axi --json --no-credential-refresh --max-age 300s 2>/dev/null </dev/null) &&
    [ -n "$snapshot" ]; then
    candidates=()
    while IFS="|" read -r h m _; do candidates+=(--candidate "$h:$m"); done <<< "$profiles"
    rc=0; chosen=$(bash "$SCRIPT_DIR/fm-quota-choose.sh" "${candidates[@]}" <<< "$snapshot" 2>/dev/null) || rc=$?
    case "$rc" in
      0) while IFS= read -r line; do
           IFS="|" read -r h m _ <<< "$line"
           [ "$h $m" != "$chosen" ] || { profile=$line; break; }
         done <<< "$profiles" ;;
      1) skip capacity dispatch-quota "every profile of dispatch category '$category' is out of quota" ;;
    esac
  fi
  IFS="|" read -r h m e <<< "$profile"
  [ -n "$m" ] || m=$(sed -n 's/^Dispatch model: //p' "$BRIEF" | head -n 1)
  [ -n "$e" ] || e=$(sed -n 's/^Dispatch effort: //p' "$BRIEF" | head -n 1)
  [ -n "$e" ] || e=$FALLBACK_EFFORT
  case "$e" in low|medium|high|xhigh|max) ;; *) need intake-effort "a 'Dispatch effort:' line" "dispatch category '$category' needs a recorded effort; add a 'Dispatch effort: <level>' line to its brief" ;; esac
  [ -n "$m" ] && [ "$m" != default ] || need intake-model "a 'Dispatch model:' line" "dispatch category '$category' needs a concrete model; add a 'Dispatch model: <name>' line to its brief"
else
  h=$(sed -n 's/^Dispatch harness: //p' "$BRIEF" | head -n 1)
  m=$(sed -n 's/^Dispatch model: //p' "$BRIEF" | head -n 1)
  e=$(sed -n 's/^Dispatch effort: //p' "$BRIEF" | head -n 1)
  [ -n "$h" ] && [ -n "$m" ] && [ "$m" != default ] ||
    need intake-profile "'Dispatch harness:' and 'Dispatch model:' lines" 'brief needs a selected dispatch harness and model'
  case "$e" in low|medium|high|xhigh|max) ;; *) need intake-effort "a 'Dispatch effort:' line" 'brief needs a selected dispatch effort' ;; esac
fi
}

if [ "$PROFILE_ONLY" = 1 ]; then
  select_profile
  need_report
  printf '%s\n' "$h" "$m" "$e"
  exit 0
fi

! fm_autodispatch_paused "$STATE" || { echo "automatic dispatch is paused; nothing was launched" >&2; exit 77; }
[ ! -f "$STATE/$ID.meta" ] || exit 78
! fm_dispatch_wait_has_request "$STATE/$ID.spawn-deferred" || exit 75
fm_dispatch_wait_may_retry "$ID" || exit 78

ready_rows=$(tasks ready 2>/dev/null) || skip internal ready-reader "could not read ready work"
ROW=$(python3 -c '
import csv, sys
found_view = rows = False
for line in sys.stdin:
    if line.startswith("ready: 0 "):
        found_view = True
        break
    if line.startswith("ready["):
        found_view = rows = True
    elif rows:
        if not line.startswith("  "): break
        f = next(csv.reader([line.strip()], strict=True))
        if len(f) < 4: sys.exit(1)
        if f[0] == sys.argv[1]: print(f[2] + "|" + f[3]); break
if not found_view: sys.exit(1)
' "$ID" <<< "$ready_rows") || skip internal ready-reader "could not parse ready work"
[ -n "$ROW" ] || { echo "task is no longer ready for automatic dispatch" >&2; exit 78; }
IFS='|' read -r KIND REPO <<< "$ROW"

[ -f "$BRIEF" ] || skip dependency intake-brief "no brief"
# A brief still being written is not ready work; fm-spawn.sh would refuse it.
# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"
if fm_brief_task_placeholders_present "$BRIEF" || ! fm_brief_task_content_valid "$BRIEF"; then
  skip dependency intake-brief "brief is not written yet; finish its task sections"
fi
if fm_dispatch_explicit_order "$ID" "$KIND" "$BRIEF"; then
  skip dependency explicit-order "$FM_DISPATCH_EXPLICIT_ORDER"
fi
if [ -z "$REPO" ] || [ "$REPO" = - ]; then
  REPO=
  need intake-repository 'a repo on its row' 'task has no repo'
fi
MODE=
if [ "$KIND" != scout ]; then
  MODE=$(sed -n 's/^Delivery contract: mode=\([^ ]*\).*$/\1/p' "$BRIEF" | head -n 1)
  [ -n "$MODE" ] || need intake-delivery "a 'Delivery contract: mode=' line" 'brief has no ship delivery contract'
fi
PROJ=
if [ -z "$REPO" ]; then
  :
elif [ -d "$PROJECTS/$REPO" ]; then
  PROJ="$PROJECTS/$REPO"
else
  line=$(grep -F -- "- $REPO [" "$DATA/projects.md" 2>/dev/null | head -n 1)
  [ -n "$line" ] || line=$(grep -F -- "- $REPO - " "$DATA/projects.md" 2>/dev/null | head -n 1)
  for p in $(printf '%s\n' "$line" | grep -o '/[A-Za-z0-9._/-]*' | sed 's/[.,;]*$//'); do
    if [ -d "$p/.git" ] || [ -f "$p/.git" ]; then PROJ=$p; break; fi
  done
fi
[ -z "$REPO" ] || [ -n "$PROJ" ] ||
  need intake-project "a project directory for $REPO" "no project directory for repo $REPO"

if [ "$KIND" = scout ]; then
  args=("$ID" "$PROJ" --scout)
else
  FORGE='' YOLO=''
  if [ -n "$PROJ" ]; then
    FORGE=$("$SCRIPT_DIR/fm-project-mode.sh" --forge "$REPO" 2>/dev/null) ||
      need intake-project "a registry entry for $REPO" "registry entry for $REPO does not resolve"
    YOLO=$("$SCRIPT_DIR/fm-project-mode.sh" "$REPO" 2>/dev/null | cut -d' ' -f2)
    case "$YOLO" in on|off) ;; *) need intake-project "a yolo posture for $REPO" "no registered yolo posture for $REPO" ;; esac
  fi
  if [ "$MODE" = local-only ] && [ -n "$PROJ" ] && [ -f "$FM_HOME/.fm-secondmate-home" ]; then
    # shellcheck source=bin/fm-secondmate-parent-lib.sh
    . "$SCRIPT_DIR/fm-secondmate-parent-lib.sh"
    if fm_secondmate_parent_returns_project "$FM_HOME" "$PROJ"; then YOLO=off; fi
  fi
  case "$FORGE" in gerrit|external) YOLO=off ;; esac

  args=("$ID" "$PROJ" --mode "$MODE" --yolo "$YOLO")

  BRANCH=$(sed -n 's/^Ship branch: //p' "$BRIEF" | head -n 1)
  case "$BRANCH" in
    *"$ID") prefix=${BRANCH%"$ID"}; [ "$prefix" = fm/ ] || args+=(--branch-prefix "$prefix") ;;
  esac
fi
BASE=$(sed -n 's/^Base branch: //p' "$BRIEF" | head -n 1)
[ -z "$BASE" ] || args+=(--base-branch "$BASE")

select_profile
args+=(--harness "$h")
[ -z "$m" ] || args+=(--model "$m")
[ -z "$e" ] || args+=(--effort "$e")

need_report
! fm_dispatch_wait_has_request "$STATE/$ID.spawn-deferred" || exit 75
fm_dispatch_wait_clear "$ID" selection || exit 1
FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" FM_SPAWN_NO_GUARD=1 FM_AUTODISPATCH=1 \
  exec "$SCRIPT_DIR/fm-spawn.sh" "${args[@]}" </dev/null
