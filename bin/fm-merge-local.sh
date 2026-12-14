#!/usr/bin/env bash
# Perform the approved local merge for a local-only ship task: fast-forward the
# project's default branch to the crewmate's immutable ship branch recorded in
# state/<task-id>.meta ("fm/<id>" for records created before that field existed).
#
# This is firstmate's merge gate-action (the captain's merge authority applied
# locally instead of via a GitHub PR). It is the one sanctioned exception to hard
# rule #1 "never run state-changing git in projects/", and it is narrow: it only
# runs for mode=local-only tasks, only after the captain approves (or yolo=on
# auto-approves), and only as a clean fast-forward. A branch that fell behind
# the default is first rebased in a throwaway clone with normal Git hooks;
# a rebase failure refuses with the exact cause and changes nothing.
# When Firstmate's audience inventory applies, validate the candidate default
# and any rebased private overlay before moving the delivery or installed refs.
# See SUPERVISOR.md prime directives, project management, and task lifecycle.
# The task's existing per-task control lock serializes the captain-hold check
# through that fast-forward. A still-held or unreadable row refuses before the
# merge, so a captain approval must be recorded as an `answer --release` before
# this entrypoint is invoked. The lock ends when the fast-forward returns;
# docs/captain-hold-lifecycle.md owns the accepted merge-to-cleanup residual.
# The final exact-head review check holds the review writer's lock through the
# ref movement. The watcher retries exit 75 after a newly opened gate clears.
# Each successful movement records the integration task and request in the
# default branch reflog and the anonymized installation diagnostics.
# After the project's own checkout holds the landed work (the fast-forward, or
# the rebase of its local integration branch), a project that declares a
# service in config/restart/<project directory name> gets it restarted and
# verified, without asking: line `restart=<command>` runs first, then line
# optional `verify=<command>` (retried FM_RESTART_VERIFY_TRIES times, default 5, waiting
# FM_RESTART_VERIFY_WAIT seconds, default 1). Both run with bash in the project
# checkout. A failure only warns on stderr; it never changes the merge result.
# A project with no declaration is untouched. docs/configuration.md owns it.
# Usage: fm-merge-local.sh [--expect-head <full-reviewed-commit>] <task-id>
# A reviewed local-operation landing can use the native preserved delivery
# after the worker closes. It still lands through the ordinary default/overlay
# path, and refuses held rows and a different receipt or branch tip.
#        fm-merge-local.sh --apply-preserved-local <task-id> <reviewed-head> <local-head>
# Apply one preserved Firstmate revision to its installed integration checkout.
# The host must review the actual invocation with both full commit IDs.
# Git records the reviewed source on the new local commit. This step leaves
# the default branch, task state, and transport for their normal owners.
# Recover a local-only project's installed overlay after reviewing the exact
# project, old local head, current default, and prepared bundle head:
#        fm-merge-local.sh --apply-overlay-resolution <absolute-project-dir> <old> <base> <new> <bundle> <bundle-head-ref>
# Use full commit IDs and a full refs/heads/... bundle ref. The command checks
# tree preservation, supports an inactive overlay or a clean active overlay in
# the project checkout, and records the applied transition in its branch reflog.
# Failed local attempts on a bound operator installation publish their receipt
# through fm-install-followup.sh without changing the merge's own exit status.
# Internal: fm-merge-local.sh [--expect-head <full-reviewed-commit>] --remote <task-id> <fetched-remote-ref> <announced-head>
# Remote exit 75 means landing waits for the captain.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
# shellcheck source=bin/fm-local-operation-lib.sh
. "$SCRIPT_DIR/fm-local-operation-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-local-branch-lib.sh
. "$SCRIPT_DIR/fm-local-branch-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
REMOTE_REF=
REMOTE_HEAD=
PRESERVED_HEAD=
EXPECTED_LOCAL=
EXPECTED_HEAD=
PRESERVED_MERGE=0
PRESERVED_ROW_STATE=
OVERLAY_RESOLUTION=0
if [ "${1:-}" = --apply-overlay-resolution ]; then
  if [ "$#" -ne 7 ] || [[ "$2" != /* ]] ||
    ! [[ $3 =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ && $4 =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ &&
      $5 =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ && $7 = refs/heads/* ]] ||
    ! git check-ref-format "$7"; then
    echo "usage: fm-merge-local.sh --apply-overlay-resolution <absolute-project-dir> <old> <base> <new> <bundle> <bundle-head-ref>" >&2
    exit 2
  fi
  OVERLAY_RESOLUTION=1
fi
if [ "${1:-}" = --expect-head ]; then
  if ! {
    [[ "${2:-}" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] &&
      { [ "$#" -eq 3 ] || { [ "$#" -eq 6 ] && [ "$3" = --remote ]; }; }
  }; then
    echo "error: --expect-head requires the full reviewed commit and one task id" >&2
    exit 2
  fi
  EXPECTED_HEAD=$2
  shift 2
fi
if [ "${1:-}" = --apply-preserved-local ]; then
  if [ "$#" -ne 4 ] || ! [[ $3 =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ && $4 =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]; then
    echo "error: --apply-preserved-local requires a task and both full commit IDs" >&2
    exit 2
  fi
  PRESERVED_HEAD=$3
  EXPECTED_LOCAL=$4
  set -- "$2"
fi
if [ "${1:-}" = --remote ] && [ "$#" -eq 4 ]; then
  REMOTE_REF=$3
  REMOTE_HEAD=$4
  shift
  set -- "$1"
fi
if [ "$OVERLAY_RESOLUTION" = 0 ] && { [ "$#" -ne 1 ] || ! fm_pr_task_id_valid "$1"; }; then
  echo "error: invalid local merge request" >&2
  exit 2
fi
ID=$1
fm_backlog_directory_present "$STATE" "state directory" || {
  echo "error: local merge refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
}
META="$STATE/$ID.meta"

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-local-review-lib.sh
. "$SCRIPT_DIR/fm-local-review-lib.sh"
"$FM_ROOT/bin/fm-guard.sh" || true
# Role partition: landing local-only work is MAIN-owned; the Pi supervision
# branch reports readiness and never lands (contract: bin/fm-lease-lib.sh;
# no-op in homes without a branch actor). This action is deliberately NOT
# relocated under the away-posture record: unlike the PR merge it has no
# record-side grant gate of its own, so a parked main keeps it held for the
# captain's return. This precedes reading the task record, because the wrong
# actor is refused for its role whatever it says.
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
fm_lease_forbid_branch "local-only landing (fm-merge-local)"

MERGE_CONTROL_LOCK=
PROJECT_MERGE_LOCK=
MERGE_REVIEW_LOCK=
REBASE_TMP=
merge_control_cleanup() {
  local result=$1
  [ -z "$REBASE_TMP" ] || rm -rf -- "$REBASE_TMP"
  [ -z "$MERGE_REVIEW_LOCK" ] || fm_lock_release "$MERGE_REVIEW_LOCK" || true
  [ -z "$PROJECT_MERGE_LOCK" ] || fm_lock_release "$PROJECT_MERGE_LOCK" || true
  [ -z "$MERGE_CONTROL_LOCK" ] || fm_lock_release "$MERGE_CONTROL_LOCK" || true
  if [ "$OVERLAY_RESOLUTION" = 0 ] && [ "$result" -ne 0 ] && [ "$result" -ne 75 ] &&
    [ -z "$REMOTE_REF" ] && [ -f "$DATA/$ID/brief.md" ]; then
    "$SCRIPT_DIR/fm-install-followup.sh" operator-rejection "$ID" "$result" \
      "${PRESERVED_HEAD:-${BRANCH_TIP:-${EXPECTED_HEAD:-}}}" "${PROJ:-}" >/dev/null ||
      echo "warning: could not publish $ID's installation rejection; retry the ordinary operation to recover its receipt" >&2
  fi
}
trap 'merge_control_cleanup "$?"' EXIT

check_local_review_landing() {
  local cause
  if ! cause=$(fm_local_review_landing_check "$SCRIPT_DIR" "$STATE" "$ID" "$BRANCH_TIP" 2>&1); then
    echo "error: cannot land $BRANCH_TIP: $cause" >&2
    return 75
  fi
  if [ "${FM_AUTOMATIC_LOCAL_LANDING:-0}" = 1 ] && fm_local_review_open_action "$STATE" "$ID"; then
    echo "error: task $ID has an open primary action" >&2
    return 75
  fi
  # A native hold can reserve the delivery before the reviewer is linked.
  if [ "${FM_AUTOMATIC_LOCAL_LANDING:-0}" = 1 ] || [ -f "$FM_HOME/.tasks.toml" ] || [ -f "$DATA/backlog.md" ]; then
    if fm_backlog_row_probe "$DATA" "$ID"; then
      if [ "${FM_AUTOMATIC_LOCAL_LANDING:-0}" = 1 ] && [ "$FM_BACKLOG_ROW_STATE" != 'in_flight no no' ]; then
        echo "error: task $ID no longer has an unheld in-flight backlog row" >&2
        return 75
      fi
      case "$FM_BACKLOG_ROW_STATE:$FM_BACKLOG_ROW_HOLD_KIND" in
        *' yes '*:external)
          echo "error: task $ID is still on an external hold" >&2
          return 75 ;;
      esac
    elif [ "${FM_AUTOMATIC_LOCAL_LANDING:-0}" = 1 ]; then
      echo "error: cannot read the backlog row for automatic landing of $ID" >&2
      return 1
    fi
  fi
}

require_preserved_local_primary() {
  local mode git_dir worktree
  PROJ=$FM_ROOT
  # shellcheck source=bin/fm-session-lock-lib.sh
  . "$SCRIPT_DIR/fm-session-lock-lib.sh"
  if [ -e "$FM_HOME/.fm-secondmate-home" ] || [ -L "$FM_HOME/.fm-secondmate-home" ] ||
    ! fm_session_lock_owned_by_self "$STATE"; then
    echo "error: applying a preserved revision requires the primary's local session lock" >&2
    return 1
  fi
  mode=$("$SCRIPT_DIR/fm-project-mode.sh" firstmate)
  case "$mode" in local-only\ *) ;; *) echo "error: Firstmate is not configured for local-only landing" >&2; return 1 ;; esac
  git_dir=$(git -C "$PROJ" rev-parse --absolute-git-dir) || return 1
  worktree=$(git -C "$PROJ" rev-parse --show-toplevel) || return 1
  if [ ! -d "$PROJ/.git" ] || [ ! "$git_dir" -ef "$PROJ/.git" ] || [ ! "$worktree" -ef "$PROJ" ]; then
    echo "error: a primary Firstmate checkout is required" >&2
    return 1
  fi
}

preserved_local_ship_row() { # [allow-completed-retry]
  local row branch="fm/$ID"
  [ ! -e "$META" ] && [ ! -L "$META" ] || {
    echo "error: task $ID has a live record; use the ordinary task landing" >&2; return 1
  }
  if ! fm_backlog_row_probe "$DATA" "$ID" || [ "$FM_BACKLOG_ROW_KIND" != ship ]; then
    echo "error: task $ID is not an available preserved ship" >&2
    return 1
  fi
  PRESERVED_ROW_STATE=$FM_BACKLOG_ROW_STATE
  if [ "$PRESERVED_ROW_STATE" != 'queued no no' ] &&
    { [ "${1:-}" != allow-completed-retry ] || [ "$PRESERVED_ROW_STATE" != 'done no no' ]; }; then
    printf 'error: task %s is not an available preserved ship (%s; hold=%s)\n' \
      "$ID" "$FM_BACKLOG_ROW_STATE" "${FM_BACKLOG_ROW_HOLD_KIND:-none}" >&2
    return 1
  fi
  row=$(fm_backlog_row_show "$DATA" "$ID" --full) || return 1
  if ! printf '%s\n' "$row" | grep -Fxq '  repo: firstmate' ||
    ! printf '%s\n' "$row" | grep -Fq "Preserved work: preserved-branch:$branch;"; then
    echo "error: task $ID has no matching Firstmate preserved branch evidence" >&2
    return 1
  fi
}

apply_preserved_local() {
  local branch="fm/$ID" checkout default_ref base tip hold_status=0 receipt tree dirty
  require_preserved_local_primary || return 1
  fm_lock_acquire_wait "$STATE/.control-$ID.lock" || return 1
  MERGE_CONTROL_LOCK="$STATE/.control-$ID.lock"
  fm_lock_acquire_wait "$STATE/.local-project-merge.lock" || return 1
  PROJECT_MERGE_LOCK="$STATE/.local-project-merge.lock"
  preserved_local_ship_row || return 1
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$SCRIPT_DIR/fm-captain-hold.sh" open "$ID" --distinguish-absent >/dev/null || hold_status=$?
  case "$hold_status" in 1|3) ;; *) echo "error: could not verify that $ID is free of a captain hold" >&2; return 1 ;; esac

  checkout=$(fm_local_integration_branch "$PROJ") || return 1
  default_ref="refs/heads/$(default_branch)" || return 1
  dirty=$(git -C "$PROJ" status --porcelain) || return 1
  if [ "refs/heads/$checkout" = "$default_ref" ] ||
    [ "$(git -C "$PROJ" symbolic-ref --quiet --short HEAD)" != "$checkout" ] ||
    [ -e "$PROJ/.git/CHERRY_PICK_HEAD" ] || [ -e "$PROJ/.git/MERGE_HEAD" ] || [ -e "$PROJ/.git/sequencer" ] ||
    [ -n "$dirty" ]; then
    echo "error: the project's integration checkout must be active and clean" >&2
    return 1
  fi
  base=$(git -C "$PROJ" rev-parse --verify "$default_ref") || return 1
  tip=$(git -C "$PROJ" rev-parse --verify "refs/heads/$branch^{commit}") || return 1
  if [ "$tip" != "$PRESERVED_HEAD" ] || [ "$(git -C "$PROJ" rev-list --parents -1 "$tip")" != "$tip $base" ]; then
    echo "error: preserved branch does not match the reviewed commit directly above the default branch" >&2
    return 1
  fi
  git -C "$PROJ" merge-base --is-ancestor "$base" "$EXPECTED_LOCAL" || {
    echo "error: the expected local history does not include the default branch" >&2; return 1
  }
  receipt="(cherry picked from commit $tip)"
  tree=$(git -C "$PROJ" merge-tree --write-tree "$EXPECTED_LOCAL" "$tip") || {
    echo "error: the reviewed revision cannot be applied cleanly over the expected local history" >&2; return 1
  }
  if [ "$(git -C "$PROJ" rev-parse HEAD)" = "$EXPECTED_LOCAL" ]; then
    if [ "$tree" = "$(git -C "$PROJ" rev-parse 'HEAD^{tree}')" ]; then
      echo "error: the reviewed change is already present without this application's receipt" >&2
      return 1
    fi
    if ! fm_session_lock_owned_by_self "$STATE" ||
      [ "$(git -C "$PROJ" rev-parse --verify "$default_ref")" != "$base" ] ||
      [ "$(git -C "$PROJ" rev-parse --verify "refs/heads/$branch")" != "$tip" ]; then
      echo "error: lock ownership or the reviewed references changed before application" >&2
      return 1
    fi
    git -C "$PROJ" cherry-pick --no-gpg-sign -x "$tip" >&2 || return 1
  fi
  if [ "$(git -C "$PROJ" rev-parse --verify "$default_ref")" != "$base" ] ||
    [ "$(git -C "$PROJ" rev-parse --verify "refs/heads/$branch")" != "$tip" ] ||
    [ "$(git -C "$PROJ" rev-parse --verify HEAD^)" != "$EXPECTED_LOCAL" ] ||
    [ "$(git -C "$PROJ" rev-parse --verify 'HEAD^{tree}')" != "$tree" ] ||
    ! git -C "$PROJ" show -s --format=%B HEAD | grep -Fxq -- "$receipt"; then
    echo "error: the integration checkout does not match the reviewed local application" >&2
    return 1
  fi
  printf 'preserved-local: task=%s reviewed=%s previous=%s applied=%s\n' \
    "$ID" "$tip" "$EXPECTED_LOCAL" "$(git -C "$PROJ" rev-parse HEAD)"
}

read_preserved_ready_head() {
  local receipt="$DATA/$ID/presentation.json" home
  home=$(cd -P -- "$FM_HOME" && pwd) || return 1
  if [ ! -d "$DATA/$ID" ] || [ -L "$DATA/$ID" ] || [ ! -f "$receipt" ] || [ -L "$receipt" ] ||
    ! jq -e --arg id "$ID" --arg home "$home" --arg head "$EXPECTED_HEAD" '
      .schema == "fm-task-presentation.v1" and .id == $id and .home == $home
      and .progress_record.context.kind == "ship" and .progress_record.context.mode == "local-only"
      and (.progress_record.gates["branch-ready"] |
        .source == "delivery.accepted-ready-head" and .head == $head
        and (.event | type == "string" and test("^[0-9a-f]{64}$")))
    ' "$receipt" >/dev/null 2>&1; then
    echo "error: task $ID has no accepted preserved delivery for reviewed commit $EXPECTED_HEAD" >&2
    return 1
  fi
}

default_branch() {
  local ref branch
  ref=$(git -C "$PROJ" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
  if [ -n "$ref" ]; then
    echo "${ref#origin/}"
    return 0
  fi
  for branch in main master; do
    if git -C "$PROJ" show-ref --verify --quiet "refs/heads/$branch"; then
      echo "$branch"
      return 0
    fi
  done
  return 1
}

if [ "$OVERLAY_RESOLUTION" = 1 ]; then
  # shellcheck source=bin/fm-session-lock-lib.sh
  . "$SCRIPT_DIR/fm-session-lock-lib.sh"
  if [ -e "$FM_HOME/.fm-secondmate-home" ] || [ -L "$FM_HOME/.fm-secondmate-home" ] ||
    ! fm_session_lock_owned_by_self "$STATE"; then
    echo "error: applying an overlay resolution requires the primary's local session lock" >&2
    exit 1
  fi
  # Pin Git to the named installation even when called from another checkout.
  git_env_names=$(git rev-parse --local-env-vars) || exit 1
  while IFS= read -r git_env_name; do
    unset "$git_env_name"
  done <<EOF
$git_env_names
EOF
  export GIT_NO_REPLACE_OBJECTS=1
  PROJ=$(cd -P -- "$2" && pwd) || exit 1
  mode=$(FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$DATA" "$SCRIPT_DIR/fm-project-mode.sh" "$(basename "$PROJ")") || exit 1
  case "$mode" in
    local-only\ *) ;;
    *) echo "error: the project is not configured for local-only landing" >&2; exit 1 ;;
  esac
  fm_lock_acquire_wait "$STATE/.local-project-merge.lock"
  PROJECT_MERGE_LOCK="$STATE/.local-project-merge.lock"
  DEFAULT=$(default_branch) || exit 1
  INTEGRATION=$(fm_local_integration_branch "$PROJ") || exit 1
  python3 -I "$SCRIPT_DIR/fm-overlay-resolution.py" "$PROJ" "refs/heads/$DEFAULT" "refs/heads/$INTEGRATION" "${@:3}"
  exit
fi

if [ -n "$PRESERVED_HEAD" ]; then
  apply_preserved_local
  exit
fi

if [ -z "$REMOTE_REF" ] && [ -n "$EXPECTED_HEAD" ] && [ ! -e "$META" ] && [ ! -L "$META" ]; then
  require_preserved_local_primary || exit 1
  if ! fm_local_operation "$CONFIG"; then
    echo "error: a preserved delivery requires local operation" >&2
    exit 1
  fi
  fm_lock_acquire_wait "$STATE/.control-$ID.lock"
  MERGE_CONTROL_LOCK="$STATE/.control-$ID.lock"
  BRANCH="fm/$ID"
  BRANCH_REF="refs/heads/$BRANCH"
  PRESERVED_MERGE=1
elif [ -z "$REMOTE_REF" ]; then
  [ -f "$META" ] || { echo "error: no meta for task $ID at $META" >&2; exit 1; }
  if ! fm_backlog_meta_spawn_gen_optional "$META" "$STATE"; then
    echo "error: local merge refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
    exit 1
  fi
  MERGE_EXPECTED_SPAWN_GEN=$FM_BACKLOG_META_SPAWN_GEN

  fm_lock_acquire_wait "$STATE/.control-$ID.lock"
  MERGE_CONTROL_LOCK="$STATE/.control-$ID.lock"

  if ! fm_backlog_meta_spawn_gen_optional "$META" "$STATE"; then
    echo "error: task $ID changed while waiting to merge; refusing: $FM_BACKLOG_TRANSITION_ERROR" >&2
    exit 1
  fi
  if [ "$FM_BACKLOG_META_SPAWN_GEN" != "$MERGE_EXPECTED_SPAWN_GEN" ]; then
    echo "error: task $ID changed incarnation while waiting to merge; refusing" >&2
    exit 1
  fi

  PROJ=$(grep '^project=' "$META" | cut -d= -f2-)
  MODE=$(grep '^mode=' "$META" | cut -d= -f2- || true)
  [ "$MODE" = local-only ] || { echo "error: task $ID is mode=$MODE, not local-only; merge PR tasks with bin/fm-pr-merge.sh <id> <PR url> after approval" >&2; exit 1; }

  BRANCH=$(grep '^branch=' "$META" | cut -d= -f2- || true)
  [ -n "$BRANCH" ] || BRANCH="fm/$ID"
  if ! git check-ref-format --branch "$BRANCH" >/dev/null 2>&1; then
    echo "error: task $ID has an invalid recorded ship branch '$BRANCH'" >&2
    exit 1
  fi
  BRANCH_REF="refs/heads/$BRANCH"
  # Remote Firstmate homes return their own local-only work to their primary.
  # Preserve the normal local merge path for their other projects.
  if [ -f "$FM_HOME/.fm-secondmate-home" ]; then
    # shellcheck source=bin/fm-secondmate-parent-lib.sh
    . "$SCRIPT_DIR/fm-secondmate-parent-lib.sh"
    if fm_secondmate_parent_returns_project "$FM_HOME" "$PROJ"; then
      echo "error: this branch must be integrated by the primary" >&2
      exit 1
    fi
  fi
else
  if fm_local_operation "$CONFIG"; then
    echo "remote local-only landing waits for fleet routing to resume" >&2
    exit 75
  fi
  REMOTE_POLICY=$("$SCRIPT_DIR/fm-project-mode.sh" firstmate) || exit 1
  if ! {
    [[ "$REMOTE_REF" = refs/remotes/*/* ]] && git check-ref-format "$REMOTE_REF" &&
      [ ! -e "$META" ] && [ ! -L "$META" ] && [ ! -e "$FM_HOME/.fm-secondmate-home" ] &&
      { [ "$REMOTE_POLICY" = 'local-only on' ] ||
        { [ "$REMOTE_POLICY" = 'local-only off' ] && [ -n "$EXPECTED_HEAD" ]; }; }
  }; then
    echo "error: remote Firstmate landing is unavailable or not authorized" >&2
    exit 1
  fi
  PROJ=$FM_ROOT
  BRANCH_REF=$REMOTE_REF
  BRANCH=${REMOTE_REF#refs/remotes/}
fi

# Serialize local and remote git operations on main across task ids.
fm_lock_acquire_wait "$STATE/.local-project-merge.lock"
PROJECT_MERGE_LOCK="$STATE/.local-project-merge.lock"
if [ "$PRESERVED_MERGE" = 1 ]; then
  preserved_local_ship_row allow-completed-retry || exit 1
  read_preserved_ready_head || exit 1
fi
BRANCH_TIP=$(git -C "$PROJ" rev-parse --verify --quiet "$BRANCH_REF^{commit}") || { echo "error: branch $BRANCH does not exist in $PROJ" >&2; exit 1; }

[ -z "$REMOTE_REF" ] || [ "$BRANCH_TIP" = "$REMOTE_HEAD" ] || { echo "error: remote branch changed after readiness was checked" >&2; exit 1; }
DEFAULT=$(default_branch) || { echo "error: cannot determine default branch for $PROJ; expected origin/HEAD, main, or master" >&2; exit 1; }
DEFAULT_REF="refs/heads/$DEFAULT"
BASE_TIP=$(git -C "$PROJ" rev-parse --verify "$DEFAULT_REF")
SERVICE_DECL="$CONFIG/restart/$(basename "$PROJ")"
SERVICE_RECEIPT=''
RETRY_SERVICE=0
SERVICE_HEAD=${EXPECTED_HEAD:-$BRANCH_TIP}
if [ -z "$REMOTE_REF" ]; then
  # shellcheck source=/dev/null # Canonical lint root.
  . "$SCRIPT_DIR/fm-post-install-lib.sh"
  SERVICE_RECEIPT=$(fm_post_install_service_path "$ID" "$SERVICE_HEAD")
  if [ -f "$SERVICE_RECEIPT" ] && git -C "$PROJ" merge-base --is-ancestor "$SERVICE_HEAD" "$BASE_TIP"; then
    RETRY_SERVICE=1
  fi
fi
if { [ "$RETRY_SERVICE" = 0 ] || [ "$PRESERVED_MERGE" = 1 ]; } &&
  [ -n "$EXPECTED_HEAD" ] && [ "$EXPECTED_HEAD" != "$BRANCH_TIP" ]; then
  echo "error: reviewed commit $EXPECTED_HEAD differs from $BRANCH tip $BRANCH_TIP; review the new delivery" >&2
  exit 1
fi
if [ "$PRESERVED_MERGE" = 1 ] && [ "$PRESERVED_ROW_STATE" = 'done no no' ] &&
  [ "$BASE_TIP" != "$EXPECTED_HEAD" ]; then
  echo "error: completed preserved task $ID does not match the installed default" >&2
  exit 1
fi
if [ -z "$REMOTE_REF" ] && [ "$RETRY_SERVICE" = 0 ]; then
  check_local_review_landing
fi

# The project's main checkout must be clean and on its default branch, or on
# its declared local integration branch (default + private overlay, see
# fm-local-sync.sh); there the default ref advances without a checkout and the
# integration branch is then rebased onto it.
cur=$(git -C "$PROJ" symbolic-ref --short HEAD 2>/dev/null || echo "")
INTEGRATION=
OVERLAY_BASE=
if [ "$cur" != "$DEFAULT" ]; then
  INTEGRATION=$(fm_local_integration_branch "$PROJ" 2>/dev/null || true)
  [ -n "$cur" ] && [ "$cur" = "$INTEGRATION" ] || { echo "error: $PROJ is on '$cur', expected default branch '$DEFAULT' or local integration branch '${INTEGRATION:-local}'; cannot merge safely" >&2; exit 1; }
  OVERLAY_BASE=$(git -C "$PROJ" rev-parse --verify "refs/heads/$INTEGRATION")
fi
if [ "$PRESERVED_MERGE" = 1 ] && [ -z "$INTEGRATION" ]; then
  echo "error: a preserved delivery requires the active local integration checkout" >&2
  exit 1
fi
if [ -n "$(git -C "$PROJ" status --porcelain 2>/dev/null | head -1)" ]; then
  echo "error: $PROJ has a dirty working tree; refusing to merge into it" >&2
  exit 1
fi

# Clean fast-forward only: DEFAULT must be an ancestor of BRANCH. A branch that
# fell behind because another task landed first is rebased onto DEFAULT in a
# throwaway clone before updating either branch. A conflict or a branch already
# published to a remote refuses and leaves every ref as it was.
TIP=$BRANCH_TIP
[ "$RETRY_SERVICE" = 0 ] || TIP=$SERVICE_HEAD
if [ -n "$REMOTE_REF" ]; then
  # shellcheck source=bin/fm-afk-contract.sh
  . "$SCRIPT_DIR/fm-afk-contract.sh"
  if fm_local_operation "$CONFIG" || fm_afk_contract_away_present "$STATE" ||
    { [ -e "$STATE/.afk" ] && [ "$(fm_afk_mode "$STATE")" = away ]; }; then
    echo "error: remote local-only landing waits for the captain's return" >&2
    exit 75
  fi
  if fm_local_content_in_ref "$PROJ" "$DEFAULT_REF" "$BRANCH_TIP"; then
    TIP=$BASE_TIP
  fi
fi
REBASED=
TIP_REPO=$PROJ
OVERLAY_TIP=
prepare_merge_copy() {
  [ -z "$REBASE_TMP" ] || return 0
  REBASE_TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-merge-rebase.XXXXXX") || return 1
  git clone -q --local --no-checkout "$PROJ" "$REBASE_TMP/c"
}
rebase_merge_copy() {
  local copy=$1 upstream=$2 name=$3 email=$4 hooks
  # A clone doesn't inherit the source repository's local hook configuration.
  hooks=$(git -C "$PROJ" rev-parse --path-format=absolute --git-path hooks) || return 1
  git -C "$copy" -c "core.hooksPath=$hooks" -c "user.name=$name" -c "user.email=$email" rebase --quiet "$upstream"
}
if [ "$RETRY_SERVICE" = 0 ] && ! git -C "$PROJ" merge-base --is-ancestor "$BASE_TIP" "$TIP"; then
  refuse_diverged() {
    echo "REFUSED: $BRANCH is not a fast-forward of $DEFAULT (it has diverged): $1" >&2
    echo "Have the crewmate rebase $BRANCH onto $DEFAULT, then retry. $BRANCH and $DEFAULT are unchanged." >&2
    exit 1
  }
  if [ -n "$REMOTE_REF" ]; then
    git -C "$PROJ" merge-base "$BASE_TIP" "$BRANCH_TIP" >/dev/null || refuse_diverged "no shared history"
  elif [ "$PRESERVED_MERGE" = 1 ]; then
    refuse_diverged "a preserved delivery must land the exact reviewed commit"
  elif [ -n "$(git -C "$PROJ" branch -r --contains "$BRANCH_TIP" 2>/dev/null | head -1)" ]; then
    refuse_diverged "it is already published, so it is not rewritten"
  fi
  prepare_merge_copy || refuse_diverged "could not prepare a copy to rebase in"
  TIP_REPO=$REBASE_TMP/c
  name=$(git -C "$PROJ" config user.name || git -C "$PROJ" log -1 --format=%an "$BRANCH_TIP")
  email=$(git -C "$PROJ" config user.email || git -C "$PROJ" log -1 --format=%ae "$BRANCH_TIP")
  git -C "$TIP_REPO" checkout -q --detach "$BRANCH_TIP" || refuse_diverged "could not prepare a copy to rebase in"
  if ! rebase_merge_copy "$TIP_REPO" "$BASE_TIP" "$name" "$email" >"$REBASE_TMP/rebase.out" 2>&1; then
    cat "$REBASE_TMP/rebase.out" >&2
    conflicts=$(git -C "$TIP_REPO" diff --name-only --diff-filter=U | tr '\n' ' ')
    [ -n "$conflicts" ] || refuse_diverged "rebasing onto $DEFAULT failed"
    patch=$(git -C "$TIP_REPO" rebase --show-current-patch 2>/dev/null | head -1 | cut -c1-80)
    refuse_diverged "rebasing onto $DEFAULT conflicts in: $conflicts(commit ${patch:-unknown}); resolve it in the branch"
  fi
  REBASED=$(git -C "$TIP_REPO" rev-parse HEAD)
  TIP=$REBASED
  echo "rebased $BRANCH onto $DEFAULT in a separate copy"
fi

# Bring every copy that has <branch> checked out from <old> to <new> after the
# ref moved, keeping local edits (two-way read-tree). A copy it cannot carry
# is reported, never forced; the landing itself is unaffected.
follow_checked_out_copies() {
  local branch=$1 old=$2 new=$3 line wt='' found=''
  while IFS= read -r line; do
    case "$line" in
      "worktree "*) wt=${line#worktree } ;;
      "branch refs/heads/$branch") found=$wt ;;
      "") [ -z "$found" ] || follow_one_copy "$found" "$old" "$new"; found=; wt= ;;
    esac
  done <<EOF
$(git -C "$PROJ" worktree list --porcelain)
EOF
  # The substitution drops the final blank line, so close the last record here.
  [ -z "$found" ] || follow_one_copy "$found" "$old" "$new"
}
follow_one_copy() {
  [ -d "$1" ] || return 0
  git -C "$1" read-tree -m -u "$2" "$3" >/dev/null 2>&1 \
    || echo "warning: $BRANCH landed, but its copy at $1 could not follow it; reset that copy to $BRANCH before closing it" >&2
}
# Captain rule 37: no commit whose whole message (subject or body) carries the
# word WIP, in any case, and no worker-close preservation commit, enters main.
wip=
commits=$(git -C "$TIP_REPO" rev-list "$BASE_TIP..$TIP")
for commit in $commits; do
  message=$(git -C "$TIP_REPO" log -1 --format=%B "$commit")
  if printf '%s\n' "$message" | grep -Eiqw 'wip' || [ "${message%%$'\n'*}" = "Save pending work before worker close" ]; then
    wip=$(git -C "$TIP_REPO" rev-parse --short "$commit")
    break
  fi
done
if [ -n "$wip" ]; then
  echo "REFUSED: commit $wip is marked unfinished (WIP); rewrite the unpublished branch and retry." >&2
  exit 1
fi

before=$BASE_TIP
hold_status=0
FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
  "$SCRIPT_DIR/fm-captain-hold.sh" open "$ID" --distinguish-absent || hold_status=$?
case "$hold_status" in
  0)
    echo "error: task $ID is still held for the captain; release it before merging" >&2
    [ -z "$REMOTE_REF" ] || exit 75
    exit 1
    ;;
  1|3) ;;
  *)
    echo "error: could not determine whether task $ID is still held for the captain; refusing to merge" >&2
    exit 1
    ;;
esac
check_documentation_commit() {
  local copy=$1 commit=$2
  # Earlier rebase hooks may have left tracked edits or generated files.
  git -C "$copy" -c core.hooksPath=/dev/null checkout -q --force --detach "$commit" || return 1
  git -C "$copy" clean -qffdx || return 1
  "$SCRIPT_DIR/fm-doc-audience-check.sh" --root "$copy"
}
validate_documentation() {
  local inventory=docs/documentation-audiences.json default_tip=$TIP check_copy name email overlay_tree default_tree
  # A retry verifies the original service receipt. Only an overlay that
  # still needs rebasing can change, and its upstream is today's default.
  if [ "$RETRY_SERVICE" = 1 ]; then
    [ -n "$INTEGRATION" ] || return 0
    git -C "$PROJ" merge-base --is-ancestor "$BASE_TIP" "$OVERLAY_BASE" && return 0
    default_tip=$BASE_TIP
  fi
  # Consult both commits so a delivery cannot opt out by deleting the inventory.
  if ! git -C "$TIP_REPO" cat-file -e "$default_tip:$inventory" 2>/dev/null &&
     ! git -C "$PROJ" cat-file -e "$BASE_TIP:$inventory" 2>/dev/null; then
    return 0
  fi
  # shellcheck source=bin/fm-role-lib.sh
  . "$SCRIPT_DIR/fm-role-lib.sh"
  fm_role_self_repo "$PROJ" "$FM_ROOT" || return 0
  prepare_merge_copy || return 1
  check_copy=$REBASE_TMP/c
  if [ "$RETRY_SERVICE" = 0 ]; then
    check_documentation_commit "$check_copy" "$default_tip" || return 1
  fi
  [ -n "$INTEGRATION" ] || return 0

  name=$(git -C "$PROJ" config user.name || git -C "$PROJ" show -s --format=%an "$OVERLAY_BASE") || return 1
  email=$(git -C "$PROJ" config user.email || git -C "$PROJ" show -s --format=%ae "$OVERLAY_BASE") || return 1
  # The prepared overlay is the rebase we will install. Recreate its branch
  # and upstream in the copy so Git runs the project's hooks before landing.
  git -C "$check_copy" -c core.hooksPath=/dev/null update-ref "$DEFAULT_REF" "$default_tip" || return 1
  git -C "$check_copy" -c core.hooksPath=/dev/null checkout -q -B "$INTEGRATION" "$OVERLAY_BASE" || return 1
  if ! rebase_merge_copy "$check_copy" "$DEFAULT" "$name" "$email"; then
    echo "REFUSED: rebasing $INTEGRATION onto $DEFAULT failed" >&2
    return 1
  fi
  OVERLAY_TIP=$(git -C "$check_copy" rev-parse HEAD) || return 1
  overlay_tree=$(git -C "$check_copy" rev-parse "$OVERLAY_TIP^{tree}") || return 1
  default_tree=$(git -C "$check_copy" rev-parse "$default_tip^{tree}") || return 1
  if [ "$RETRY_SERVICE" = 1 ] || [ "$overlay_tree" != "$default_tree" ]; then
    check_documentation_commit "$check_copy" "$OVERLAY_TIP" || return 1
  fi
}
if ! validate_documentation; then
  echo "REFUSED: Firstmate documentation validation failed for $BRANCH; installation and delivery refs are unchanged." >&2
  exit 1
fi

# Import only after validation. Fetching exact objects does not update refs.
if [ -n "$REBASED$OVERLAY_TIP" ]; then
  prepared=()
  [ -z "$REBASED" ] || prepared+=("$REBASED")
  [ -z "$OVERLAY_TIP" ] || prepared+=("$OVERLAY_TIP")
  git -C "$PROJ" fetch -q --no-tags --no-write-fetch-head "$REBASE_TMP/c" "${prepared[@]}" || {
    echo "error: could not import the prepared commits; nothing landed" >&2
    exit 1
  }
fi
if [ "$(git -C "$PROJ" rev-parse "$DEFAULT_REF")" != "$BASE_TIP" ] ||
   [ "$(git -C "$PROJ" rev-parse "$BRANCH_REF")" != "$BRANCH_TIP" ] ||
   [ "$(git -C "$PROJ" symbolic-ref --short HEAD)" != "$cur" ] ||
   { [ -n "$INTEGRATION" ] && [ "$(git -C "$PROJ" rev-parse "refs/heads/$INTEGRATION")" != "$OVERLAY_BASE" ]; }; then
  echo "error: the project refs or checkout changed while preparing the landing; review and retry" >&2
  exit 1
fi

if [ -z "$REMOTE_REF" ] && [ "$RETRY_SERVICE" = 0 ]; then
  # Binding a review and saving its verdict use the same lock. Preparation
  # (including rebase hooks) runs before it so a review opened then can veto.
  review_directory="$STATE/local-reviews"
  [ ! -L "$review_directory" ] && mkdir -p "$review_directory" || exit 1
  fm_lock_acquire_wait_max "$review_directory/$ID.lock" 5 || exit 75
  MERGE_REVIEW_LOCK="$review_directory/$ID.lock"
  check_local_review_landing
fi

if [ -z "$REMOTE_REF" ]; then
  SERVICE_RECEIPT=$(fm_post_install_service_path "$ID" "$TIP")
  # Publish the pending verification under the same task lock that teardown
  # checks, before it can observe the fast-forward.
  if [ -f "$SERVICE_DECL" ] && ! git -C "$PROJ" merge-base --is-ancestor "$TIP" "$BASE_TIP"; then
    fm_post_install_stage_service "$ID" "$TIP" || {
      echo "error: cannot retain pending service verification for $ID at $TIP; nothing landed" >&2
      exit 1
    }
  fi
fi
merge_status=0
if [ -n "$REBASED" ] && [ -z "$REMOTE_REF" ]; then
  git -C "$PROJ" update-ref "$BRANCH_REF" "$REBASED" "$BRANCH_TIP" || {
    echo "error: $BRANCH moved while rebasing; nothing landed" >&2
    exit 1
  }
  # Moving a ref does not move the index or files of a copy that has it
  # checked out: the worker's copy would show the new commits as reverted
  # changes and refuse to close. Carry that copy to the new tip with a
  # two-way merge, which keeps the worker's own uncommitted edits.
  follow_checked_out_copies "$BRANCH" "$BRANCH_TIP" "$REBASED"
fi
# Attach the owner and request to the actual ref change. A failed merge or one
# already up to date contributes no movement. Preserve landing if attribution
# is unavailable while reconciling an older installation.
integration_note=$(FM_HOME="$FM_HOME" python3 "$SCRIPT_DIR/fm_integration.py" "$ID" "$DATA") \
  || integration_note="firstmate integrate [\"$ID\", null]"
if [ "$RETRY_SERVICE" = 1 ]; then
  # The original delivery may be behind today's default. Its receipt is
  # still bound to its original SHA, and neither ref needs to move.
  :
elif [ -z "$INTEGRATION" ]; then
  GIT_REFLOG_ACTION="$integration_note" git -C "$PROJ" merge --ff-only "$TIP" >/dev/null || merge_status=$?
else
  git -C "$PROJ" update-ref -m "$integration_note" "$DEFAULT_REF" "$TIP" "$BASE_TIP" || merge_status=$?
fi
[ -z "$MERGE_REVIEW_LOCK" ] || fm_lock_release "$MERGE_REVIEW_LOCK" || true
MERGE_REVIEW_LOCK=
[ -z "$MERGE_CONTROL_LOCK" ] || fm_lock_release "$MERGE_CONTROL_LOCK" || true
MERGE_CONTROL_LOCK=
[ "$merge_status" -eq 0 ] || exit "$merge_status"
after=$(git -C "$PROJ" rev-parse --verify "refs/heads/$DEFAULT")
# shellcheck source=bin/fm-merge-outcome-lib.sh
. "$SCRIPT_DIR/fm-merge-outcome-lib.sh"
if [ "$before" != "$after" ]; then
  # shellcheck source=bin/fm-diag.sh
  . "$SCRIPT_DIR/fm-diag.sh"
  integration_request=$(printf '%s' "${integration_note#firstmate integrate }" | jq -r '.[1] // empty') || integration_request=
  fm_diag_emit integration.ok "task=$ID" "project=$PROJ" "request=$integration_request"
  fm_merge_notify_waiters "$FM_HOME" "$STATE" "$ID" "$PROJ"
  # Like a PR merge, a local landing reaches its supervisor as a durable
  # outcome rather than depending on an agent remembering it: a landing
  # started in the background otherwise returns nothing, and its follow-ups
  # were lost on 11 Dec. A remote landing reports through its own route.
  if [ -z "$REMOTE_REF" ] && ! fm_parent_channel_destination "$FM_HOME" "$STATE" >/dev/null 2>&1; then
    fm_wake_append check "merged-$ID-local-$after" \
      "check: merge landed: $ID local $DEFAULT ${before:0:7} -> ${after:0:7} in $PROJ" ||
      echo "warning: $ID landed, but its outcome could not be queued for the supervisor" >&2
  fi
  if [ -f "$DATA/secondmates.md" ] && ! fm_local_operation "$CONFIG"; then
    sync_args=(--sync)
    [ -z "$REMOTE_REF" ] || sync_args+=("${BRANCH%%/*}")
    FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-remote-land.sh" "${sync_args[@]}" </dev/null >/dev/null 2>&1 &
  fi
fi
# A separate integration task can land a previously preserved fm/<id> branch.
# Reconcile only matching queued rows whose exact branch is now contained in the
# local default; ordinary task branches and captain-held rows stay untouched.
reconcile_preserved_branches() {
  local branch preserved_id row state refs gate_status
  fm_backlog_transition_applies "$CONFIG" "$DATA" ship || gate_status=$?
  case "${gate_status:-0}" in
    0) ;;
    1) return 0 ;;
    *)
      echo "warning: $ID landed, but backlog reconciliation could not be configured ($FM_BACKLOG_TRANSITION_ERROR)" >&2
      return 0
      ;;
  esac
  refs=$(git -C "$PROJ" for-each-ref --format='%(refname:short)' refs/heads/fm/) || {
    echo "warning: $ID landed, but preserved branches could not be listed for backlog reconciliation" >&2
    return 0
  }
  while IFS= read -r branch; do
    case "$branch" in fm/*) preserved_id=${branch#fm/} ;; *) continue ;; esac
    [ "$PRESERVED_MERGE" != 1 ] || [ "$preserved_id" = "$ID" ] || continue
    fm_pr_task_id_valid "$preserved_id" || continue
    git -C "$PROJ" merge-base --is-ancestor "$branch" "$DEFAULT" || continue
    if ! fm_backlog_row_probe "$DATA" "$preserved_id"; then
      [ "$FM_BACKLOG_ROW_RESULT" = not_found ] && continue
      echo "warning: $ID landed, but preserved task $preserved_id could not be read ($FM_BACKLOG_ROW_ERROR)" >&2
      continue
    fi
    state=${FM_BACKLOG_ROW_STATE%% *}
    [ "$state" = queued ] && [ "$FM_BACKLOG_ROW_HOLD_KIND" != captain ] || continue
    [ "$PRESERVED_MERGE" != 1 ] || [ "$FM_BACKLOG_ROW_STATE" = 'queued no no' ] || continue
    git -C "$PROJ" merge-base --is-ancestor "$branch" HEAD || continue
    # The merge stages this receipt before advancing the default. A different
    # landing may encounter it while the service still needs verification.
    fm_post_install_landed_service_head "$preserved_id" "$PROJ" "$DEFAULT_REF" >/dev/null && continue
    row=$(fm_backlog_row_show "$DATA" "$preserved_id" --full) || {
      echo "warning: $ID landed, but preserved task $preserved_id's deliverable could not be read" >&2
      continue
    }
    printf '%s\n' "$row" | grep -Fq "preserved-branch:$branch" || continue
    if ! fm_backlog_done "$DATA" "$preserved_id" --note "local main via integration $ID"; then
      echo "warning: $ID landed, but preserved task $preserved_id could not be closed ($FM_BACKLOG_TRANSITION_ERROR)" >&2
    fi
  done <<EOF
$refs
EOF
}
restart_after_landing() {
  local decl=$1 restart verify tries wait n=0
  [ -f "$decl" ] || return 0
  restart=$(sed -n 's/^restart=//p' "$decl" | head -n 1)
  verify=$(sed -n 's/^verify=//p' "$decl" | head -n 1)
  if [ -z "${restart//[[:space:]]/}" ]; then
    echo "warning: $ID landed; service verification is pending: no restart command in $decl" >&2
    return 1
  fi
  if ! (cd "$PROJ" && bash -c "$restart") >&2; then
    echo "warning: $ID landed, but its restart command failed: $restart" >&2
    return 1
  fi
  echo "restarted $(basename "$PROJ")"
  if [ -z "${verify//[[:space:]]/}" ]; then
    echo "warning: $ID landed and $(basename "$PROJ") restarted; service verification is pending: no verify command in $decl" >&2
    return 1
  fi
  tries=${FM_RESTART_VERIFY_TRIES:-5}
  wait=${FM_RESTART_VERIFY_WAIT:-1}
  while [ "$n" -lt "$tries" ]; do
    if (cd "$PROJ" && bash -c "$verify") >/dev/null 2>&1; then
      echo "verified $(basename "$PROJ") responds"
      return 0
    fi
    n=$((n + 1))
    [ "$n" -ge "$tries" ] || sleep "$wait"
  done
  echo "warning: $ID landed and $(basename "$PROJ") restarted, but it did not answer its verify command: $verify" >&2
  return 1
}
finish_local_landing() {
  if [ -n "$SERVICE_RECEIPT" ] && [ "$before" = "$after" ] && [ ! -f "$SERVICE_RECEIPT" ]; then
    return 0
  fi
  if [ -f "$SERVICE_RECEIPT" ] && [ ! -f "$SERVICE_DECL" ]; then
    echo "warning: $ID landed; service verification is pending: restore $SERVICE_DECL to retry" >&2
    return 0
  fi
  restart_after_landing "$SERVICE_DECL" || return 0
  [ -n "$SERVICE_RECEIPT" ] && { [ "$before" != "$after" ] || [ -f "$SERVICE_RECEIPT" ]; } || return 0
  git -C "$PROJ" merge-base --is-ancestor "$TIP" HEAD || return 0
  fm_post_install_record "$ID" "$TIP" || echo "warning: $ID installed; could not record its Stop continuation" >&2
}
if [ -z "$REMOTE_REF" ]; then
  # Retain the ready-head/integration facts through the same presentation owner.
  # A failed publication does not undo a successful merge; reads can reconstruct
  # ancestry and the warning requires reconciliation before cleanup.
  FM_HOME="$FM_HOME" "$SCRIPT_DIR/fm-tasks-axi.sh" presentation "$ID" --reconcile >/dev/null \
    || echo "warning: $ID landed; progress receipt needs owner reconciliation before cleanup" >&2
  # Opt-in fleet activity ledger (docs/fleet-ledger.md); off costs one file test.
  [ ! -e "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/fleet-ledger" ] || FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE "$SCRIPT_DIR/fm-fleet-ledger.sh" merged "$ID" local || true
fi
echo "merged $BRANCH into local $DEFAULT (${before:0:7} -> ${after:0:7}) in $PROJ"
# Recording the delivery above can take long under load, and an operator can
# move the integration branch meanwhile. Installing the tip prepared before
# that would drop the newer change, so rebase what is installed now instead:
# on 10 Dec a landing that took an hour to record put back an older local.
if [ -n "$OVERLAY_TIP" ] &&
  [ "$(git -C "$PROJ" rev-parse --verify "refs/heads/$INTEGRATION")" != "$OVERLAY_BASE" ]; then
  echo "warning: $INTEGRATION moved while $ID was recorded; rebasing the installed $INTEGRATION instead of the prepared tip" >&2
  OVERLAY_TIP=
fi
if [ -n "$OVERLAY_TIP" ]; then
  if ! git -C "$PROJ" reset --keep "$OVERLAY_TIP"; then
    echo "warning: $BRANCH landed on $DEFAULT, but the verified $INTEGRATION tip could not be installed" >&2
    [ -n "$REMOTE_REF" ] || exit 3
    exit 0
  fi
  echo "rebased $INTEGRATION onto $DEFAULT in $PROJ"
elif [ -n "$INTEGRATION" ]; then
  name=$(git -C "$PROJ" config user.name || git -C "$PROJ" show -s --format=%an "$INTEGRATION")
  email=$(git -C "$PROJ" config user.email || git -C "$PROJ" show -s --format=%ae "$INTEGRATION")
  if git -C "$PROJ" -c "user.name=$name" -c "user.email=$email" rebase --quiet "$DEFAULT" >/dev/null; then
    echo "rebased $INTEGRATION onto $DEFAULT in $PROJ"
  else
    git -C "$PROJ" rebase --abort || true
    echo "warning: $BRANCH landed on $DEFAULT, but rebasing $INTEGRATION onto it conflicted and was aborted; $INTEGRATION is unchanged. Resolve with: git -C $PROJ rebase $DEFAULT" >&2
    [ -n "$REMOTE_REF" ] || exit 3
    exit 0
  fi
fi
finish_local_landing
[ -n "$REMOTE_REF" ] || reconcile_preserved_branches
