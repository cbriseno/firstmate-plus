#!/usr/bin/env bash
# Archive an idle task's Git copy without closing the task.
# Usage: FM_HOME=<home> fm-worktree-archive.sh sweep
#        FM_HOME=<home> fm-worktree-archive.sh oldest <project> [<exclude-task>]
#        FM_HOME=<home> fm-worktree-archive.sh reclaim <project> <exclude-task>
#        FM_HOME=<home> fm-worktree-archive.sh maintain
# reclaim visits confirmed parked workers in park order. If a branch save
# cannot keep the full state, it tries archive custody for that same copy.
# It then tries stale records and the normal oldest policy.
# maintain reconciles one retired worker,
# then runs the normal resumable archive sweep and resume retry.
# oldest first returns one copy whose lease has no matching copy record in any
# local home (FM_WORKTREE_ARCHIVE_ORPHAN_AGE seconds after leasing, default
# 3600), when the copy is clean, quiet and its commit is on a branch or tag.
# sweep archives one eligible task from this home. oldest limits selection to
# one project when an acquisition filled its pool. Exit 75 when nothing can
# be returned. Both serialize each transaction against teardown and resume.
# A sweep keeps each refusal in state/worktree-archive-refused/<task> and
# skips that task until one of its records or its copy changes, or for
# FM_WORKTREE_ARCHIVE_REFUSED_RECHECK seconds (default 3600). A busy lock is
# not a refusal. oldest always rechecks, because a launch is waiting for it.
# Automatic preserving closes use the same home guard and deadline as
# completion (fm-watch-close.py). An interrupted or contended guard defers
# this request with status 75 before any alternative return is attempted.
set -u

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd)
FM_HOME=${FM_HOME:?worktree archive requires the owning Firstmate home}
STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}
DATA=${FM_DATA_OVERRIDE:-$FM_HOME/data}
CONFIG=${FM_CONFIG_OVERRIDE:-$FM_HOME/config}

# shellcheck source=bin/fm-gate-refuse-lib.sh
. "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
fm_refuse_if_gate_agent
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$SCRIPT_DIR/fm-control-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-tangle-lib.sh
. "$SCRIPT_DIR/fm-tangle-lib.sh"
# shellcheck source=bin/fm-local-branch-lib.sh
. "$SCRIPT_DIR/fm-local-branch-lib.sh"
# shellcheck source=bin/fm-nm-run-lib.sh
. "$SCRIPT_DIR/fm-nm-run-lib.sh"
# shellcheck source=/dev/null # Canonical lint root.
. "$SCRIPT_DIR/fm-post-install-lib.sh"
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-worktree-archive-lib.sh
. "$SCRIPT_DIR/fm-worktree-archive-lib.sh"

archive_candidates() { # <project or empty> <excluded task> [<only task>] [parked|reconcile]
  python3 -B - "$SCRIPT_DIR/fm-worktree-custody.py" "$STATE" "$@" <<'PY'
import importlib.util
from pathlib import Path
import re
import subprocess
import sys
import time

spec = importlib.util.spec_from_file_location("custody", sys.argv[1])
custody = importlib.util.module_from_spec(spec)
spec.loader.exec_module(custody)
state, project, excluded = sys.argv[2:5]
only, mode = (sys.argv[5:] + ["", ""])[:2]
directory = Path(state)
candidates = []
excluded_tasks = {excluded} if project else set(excluded.splitlines())
epoch = time.time() - 86400
for path in ([directory / (only + ".meta")] if only else directory.glob("*.meta")):
    task = path.stem
    if task in excluded_tasks or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*", task):
        continue
    try:
        if path.is_symlink() or not path.is_file():
            continue
        meta = dict(line.split("=", 1) for line in path.read_text().splitlines() if "=" in line)
        if meta.get("kind") not in ("ship", "scout") or meta.get("remote_host") or meta.get("installation_audit") == "1":
            continue
        if project and Path(meta["project"]).resolve() != Path(project).resolve():
            continue
        if not meta.get("worktree") and mode != "reconcile":
            if meta.get("archive_ref") and meta.get("archive_source_released") == "0":
                candidates.append((float(meta.get("archive_idle_since", "0")), task))
            continue
        status = directory / (task + ".status")
        parked = directory / (task + ".parked")
        if mode == "parked":
            if parked.is_file() and not parked.is_symlink() and "park_phase=parked" in parked.read_text().splitlines():
                candidates.append((parked.stat().st_mtime, task))
            continue
        if mode == "reconcile":
            last_used = max(p.stat().st_mtime for p in (path, status) if p.exists())
            if parked.is_file() or last_used < epoch:
                candidates.append((last_used, task))
            continue
        if not parked.is_file():
            terminal = re.compile(r"^(done|failed)(?: \[[^\]]+\])*:", re.MULTILINE)
            if not status.is_file() or not terminal.search(status.read_text()):
                continue
        paths = [path, status, parked, directory / (task + ".turn-ended"),
                 directory / (task + ".progress")]
        last_used = max(p.stat().st_mtime for p in paths if p.exists())
        if last_used < epoch:
            last_used = max(last_used, custody.last_used(custody.Git(meta["worktree"])))
        if last_used < epoch:
            candidates.append((last_used, task))
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError):
        # An unreadable record gives no authority to return this task's copy.
        continue
for last_used, task in sorted(candidates):
    print(f"{last_used:.9f}\t{task}")
PY
}

archive_delivery_clear() { # <meta> <task> <project> <worktree> [branch-ready]
  local meta=$1 task=$2 project=$3 worktree=$4 kind mode status verb base tip review=
  local declaration="$DATA/$2/presentation.json"
  kind=$(fm_meta_get "$meta" kind)
  mode=$(fm_meta_get "$meta" mode)
  status=$(status_last_phase_line "$STATE/$task.status")
  status_line_verb "$status" verb
  # A published or ready branch can still be required by the landing owner.
  [ -z "$(fm_meta_get "$meta" pr)" ] || return 1
  if [ "$kind:$mode" = ship:local-only ] && [ -d "$STATE/.post-install-continuations" ]; then
    base=$(fm_meta_get "$meta" base_branch)
    [ -n "$base" ] || base=$(fm_default_branch "$project") || return 1
    ! fm_post_install_landed_service_head "$task" "$project" "refs/heads/$base" >/dev/null || return 1
  fi
  if [ "$kind:$verb" = ship:done ] && [ "${5:-}" != branch-ready ]; then
    [ "$mode" = local-only ] || return 1
    base=$(fm_meta_get "$meta" base_branch)
    [ -n "$base" ] || base=$(fm_default_branch "$project") || return 1
    tip=$(fm_meta_get "$meta" branch)
    [ -n "$tip" ] || return 1
    fm_local_head_in_base "$worktree" "$base" "refs/heads/$tip" || return 1
  fi
  if [ -e "$declaration" ] || [ -L "$declaration" ]; then
    review=$(python3 -BI - "$SCRIPT_DIR" "$DATA" "$task" <<'PY'
import sys

sys.path.insert(0, sys.argv[1])
from fm_delivery import home_path, read_presentation

record = read_presentation(home_path(), sys.argv[3], sys.argv[2], declaration_only=True)
if not (record.get("evidence") or {}).get("available"):
    sys.exit(1)
print((record["presentation"]["outcome"] or {}).get("review") or "")
PY
    ) || return 1
  fi
  [ "$review" != needed ] || return 1
  [ "$kind:$verb" != scout:done ] || [ "$review" = 'done' ] || return 1
  if [ "$mode" = no-mistakes ]; then
    local overview
    overview=$(fm_nm_run_checked "$worktree" 15 axi status) || return 1
    ! fm_nm_run_is_active "$overview" && ! fm_nm_run_is_pipeline_owned_active "$overview" || return 1
  fi
  fm_lavish_in_use_refuse "$FM_HOME" "$STATE" "$task" archive
}

archive_try_preserving_close() { # <task> <parked|reconcile> <project>
  local task=$1 selection=$2 project=$3 meta="$STATE/$1.meta" worktree generation parent rc=0
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 1
  worktree=$(fm_meta_get "$meta" worktree)
  [ "$(fm_meta_get "$meta" project)" -ef "$project" ] || return 1
  if [ -d "$worktree" ]; then
    fm_treehouse_pool_slot "$project" "$worktree" || return 1
  else
    [ "$selection" = reconcile ] && [ -z "$(fm_meta_get "$meta" archive_ref)" ] || return 1
  fi
  generation=$(fm_meta_get "$meta" spawn_gen)
  archive_delivery_clear "$meta" "$task" "$project" "$worktree" branch-ready || return 1
  fm_current_pid parent || return 76
  _fm_wake_require_timeout || return 76
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    python3 -B "$SCRIPT_DIR/fm-watch-close.py" --archive "$$" "$parent" "${FM_ARCHIVE_WATCH_PID:-0}" \
      "${FM_WORKER_CLOSE_TIMEOUT_SECS:-}" "$(fm_timeout_grace)" "$task" --preserve --legacy-record \
      --preserve-if "$selection" "$generation" "$project" || rc=$?
  # Keep the ordinary refusal and custody paths. An unknown outcome cannot
  # authorize another attempt against the same copy in this operation.
  case "$rc" in
    0|4) return 0 ;;
    1|75) return "$rc" ;;
    79) if [ "${FM_ARCHIVE_CLASSIFY_REFUSAL:-0}" != 1 ] || [ "$selection" != reconcile ]; then return 76; fi
        return 79 ;;
    *) return 76 ;;
  esac
}

archive_reconcile() ( # [project] [excluded task], bounded to one successful close
  local restriction=${1:-} excluded=${2:-} data listing rows task _age candidates project line rc
  candidates=$(archive_candidates "$restriction" "$excluded" '' reconcile) || return 1
  [ -n "$candidates" ] || return 75
  fm_backlog_transition_applies "$CONFIG" "$DATA" ship || return 75
  data=$(fm_backlog_data_absolute "$DATA") || return 75
  listing=$(fm_backlog_task_wait_states "$data" "$CONFIG") || return 1
  rows=$'\n'$(awk -F '\t' '!seen[$1]++ {print $1 "=" $2}' <<< "$listing")$'\n'
  while IFS=$'\t' read -r _age task; do
    [ -n "$task" ] || continue
    case "$rows" in
      *$'\n'"$task=0"$'\n'*) ;;
      *$'\n'"$task=1"$'\n'*)
        line=$(status_last_phase_line "$STATE/$task.status")
        [[ "$(status_line_note "$line")" == 'ready in branch '* ]] || continue ;;
      *$'\n'"$task="*) continue ;;
      *$'\n''*=3'$'\n'*) ;;
      *) continue ;;
    esac
    project=$(fm_meta_get "$STATE/$task.meta" project)
    [ -d "$project" ] || continue
    if [ -n "$restriction" ]; then
      [ -d "$(fm_meta_get "$STATE/$task.meta" worktree)" ] || continue
    else
      if [ ! -f "$STATE/$task.backlog-close" ] &&
         archive_refusal_stands "$task" "$(archive_refusal_marker "$task" reconcile)"; then continue; fi
    fi
    if ! fm_archive_inbox_clear "$STATE/$task.inbox"; then
      if [ -z "$restriction" ]; then
        archive_refusal_record "$task" reconcile 'unread steering requires disposition'
      fi
      printf 'Refused preserving close for %s: unread steering requires disposition\n' "$task" >&2
      continue
    fi
    rc=0
    # A foreground slot request bypasses all negative receipts. Only the
    # periodic pass asks teardown to distinguish validation from contention.
    if [ -n "$restriction" ]; then
      archive_try_preserving_close "$task" reconcile "$project" || rc=$?
    else
      FM_ARCHIVE_CLASSIFY_REFUSAL=1 archive_try_preserving_close "$task" reconcile "$project" || rc=$?
    fi
    [ "$rc" != 0 ] || return 0
    [ "$rc" != 76 ] || return 76
    if [ -z "$restriction" ] && [ "$rc" != 75 ]; then archive_refusal_record "$task" reconcile; fi
  done <<< "$candidates"
  return 75
)

archive_terminal_park() { # <task> <meta>
  local task=$1 meta=$2 verb status worktree project
  fm_task_parking_confirmed "$STATE/$task.parked" && return 0
  status=$(status_last_phase_line "$STATE/$task.status")
  status_line_verb "$status" verb
  case "$verb" in done|failed) ;; *) return 1 ;; esac
  worktree=$(fm_meta_get "$meta" worktree)
  project=$(fm_meta_get "$meta" project)
  fm_treehouse_pool_slot "$project" "$worktree" || return 1
  archive_delivery_clear "$meta" "$task" "$project" "$worktree" || return 1
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
    bash "$SCRIPT_DIR/fm-control.sh" "$task" park --when-idle >&2
}

archive_try_task() ( # <task> <idle epoch> <project restriction> [parked]
  local task=$1 age=$2 restriction=$3 selection=${4:-}
  local meta="$STATE/$task.meta" parked="$STATE/$task.parked" project path generation mark inventory slot lease holder prefix checkpoint declaration
  local project_lock control_lock meta_lock control_held=0 meta_held=0 previously_parked=0
  project=$(fm_meta_get "$meta" project)
  [ -d "$project" ] && { [ -z "$restriction" ] || [ "$project" -ef "$restriction" ]; } || return 1
  path=$(fm_meta_get "$meta" worktree)
  if [ -n "$path" ]; then
    if fm_task_parking_confirmed "$parked"; then
      previously_parked=1
    else
      archive_terminal_park "$task" "$meta" || return 1
    fi
  fi
  trap 'fm_lease_guard_release' EXIT
  # A lock or lease that is only busy returns 75: nothing was decided.
  fm_lease_guard "$task" 'archive an idle worktree' || return 75
  project_lock=$(fm_treehouse_project_lock_path "$project") || return 1
  fm_lock_try_acquire "$project_lock" || return 75
  # shellcheck disable=SC2031 # The EXIT cleanup belongs to this same subshell.
  trap '
    [ "$meta_held" = 0 ] || fm_lock_release "$meta_lock"
    [ "$control_held" = 0 ] || fm_lock_release "$control_lock"
    fm_lock_release "$project_lock"
    fm_lease_guard_release
  ' EXIT
  control_lock="$STATE/.control-$task.lock"
  fm_lock_try_acquire "$control_lock" || return 75
  control_held=1
  meta_lock=$(fm_meta_lock_path "$meta") || return 1
  fm_lock_try_acquire "$meta_lock" || return 75
  meta_held=1
  [ -f "$meta" ] && [ ! -L "$meta" ] && [ "$(fm_meta_get "$meta" project)" = "$project" ] || return 1
  if [ -z "$path" ]; then
    [ -z "$(fm_meta_get "$meta" worktree)" ] && [ "$(fm_meta_get "$meta" archive_source_released)" = 0 ] || return 1
    fm_archive_return_source "$meta" "$project" "$task" || return 1
    printf 'Returned archived task %s\n' "$task"
    return 0
  fi
  [ "$(fm_meta_get "$meta" worktree)" = "$path" ] && fm_task_parking_confirmed "$parked" || return 1
  fm_backend_validate_task_endpoint "$meta" "$task" || return 1
  generation=$(fm_meta_get "$meta" spawn_gen)
  [ -n "$generation" ] && [ "$(fm_meta_get "$parked" spawn_gen)" = "$generation" ] &&
    [ "$(fm_meta_get "$parked" worktree)" = "$path" ] && [ "$(fm_meta_get "$parked" window)" = "$(fm_meta_get "$meta" window)" ] || return 1
  if [ "$previously_parked" = 1 ]; then
    [ "$(archive_candidates "$restriction" '' "$task" "$selection")" = "$age"$'\t'"$task" ] || return 1
  fi
  [ ! -e "$STATE/$task.backlog-close" ] || return 1
  declaration=$(status_last_phase_line "$STATE/$task.status")
  for mark in "$STATE/$task.inbox"/*.msg; do
    [ ! -e "$mark" ] && [ ! -L "$mark" ] || return 1
  done
  fm_archive_jobs_settled "$STATE/$task.jobs" || return 1
  archive_delivery_clear "$meta" "$task" "$project" "$path" || return 1
  python3 "$SCRIPT_DIR/fm-worker-processes.py" archive-gone "$meta" || return 1
  fm_treehouse_pool_slot "$project" "$path" || return 1
  path=$(CDPATH='' cd -- "$path" && pwd -P) || return 1
  inventory=$(fm_archive_pool "$project") || return 1
  slot=$(fm_archive_slot "$inventory" "$path") || return 1
  fm_archive_slot_quiet "$slot" || return 1
  fm_treehouse_slot_owner_state "$path" "$task"
  case "$FM_TREEHOUSE_SLOT_OWNER" in
    mine) ;;
    absent) fm_archive_no_other_record "$path" "$meta" || return 1 ;;
    *) return 1 ;;
  esac
  holder=$(jq -r '.lease_holder // ""' <<< "$slot")
  lease=$(jq -r '.lease_id // ""' <<< "$slot")
  if [ -z "$lease" ]; then
    mark=$(jq -er '.name' <<< "$slot") || return 1
    slot=$(CDPATH='' cd -- "$project" && treehouse lease "$mark" --json --lease-holder "firstmate:$task") || return 1
    [ "$(jq -r '.path' <<< "$slot")" = "$path" ] || return 1
    holder=$(jq -r '.lease_holder // ""' <<< "$slot")
    lease=$(jq -r '.lease_id // ""' <<< "$slot")
  fi
  [ "$holder" = "firstmate:$task" ] && [ -n "$lease" ] || return 1
  fm_treehouse_slot_owner_claim "$path" "$task" "$FM_HOME" || return 1
  prefix=$(fm_archive_ref_prefix "$task") || return 1
  checkpoint=$(fm_archive_checkpoint "$path" "$prefix") || return 1
  [ "$declaration" = "$(status_last_phase_line "$STATE/$task.status")" ] || return 1
  archive_delivery_clear "$meta" "$task" "$project" "$path" || return 1
  for mark in "$STATE/$task.inbox"/*.msg; do
    [ ! -e "$mark" ] && [ ! -L "$mark" ] || return 1
  done
  fm_archive_update_meta "$meta" worktree= "archive_ref=${checkpoint%% *}" "archive_oid=${checkpoint#* }" \
    "archive_source=$path" "archive_lease=$lease" "archive_idle_since=$age" "archive_gen=$generation" \
    archive_return_started=0 archive_source_released=0 archive_return_recovery_ref= || return 1
  fm_archive_return_source "$meta" "$project" "$task" || return 1
  printf 'Archived task %s in %s\n' "$task" "${checkpoint%% *}"
)

archive_maintenance() {
  local wait_file task meta harness model effort
  local -a resume_args
  # shellcheck source=bin/fm-dispatch-wait-lib.sh
  . "$SCRIPT_DIR/fm-dispatch-wait-lib.sh"
  archive_reconcile || { [ "$?" != 76 ] || return 75; }
  bash "$SCRIPT_DIR/fm-worktree-archive.sh" sweep || :
  for wait_file in "$STATE"/*.dispatch-wait; do
    [ -f "$wait_file" ] || continue
    task=${wait_file##*/}; task=${task%.dispatch-wait}
    meta="$STATE/$task.meta"
    [ -n "$(fm_meta_get "$meta" archive_ref)" ] && [ -z "$(fm_meta_get "$meta" worktree)" ] || continue
    [ "$(fm_meta_get "$meta" archive_resume_queue_owner)" = control ] || continue
    fm_task_parking_confirmed "$STATE/$task.parked" || continue
    fm_dispatch_wait_read "$task" && [ "$FM_DISPATCH_WAIT_TRIGGER" = treehouse-slot-available ] || continue
    fm_dispatch_wait_may_retry "$task" || continue
    resume_args=()
    fm_meta_get "$meta" archive_resume_harness harness
    fm_meta_get "$meta" archive_resume_model model
    fm_meta_get "$meta" archive_resume_effort effort
    [ -z "$harness" ] || resume_args+=(--harness "$harness")
    [ -z "$model" ] || resume_args+=(--model "$model")
    [ -z "$effort" ] || resume_args+=(--effort "$effort")
    if bash "$SCRIPT_DIR/fm-control.sh" "$task" resume ${resume_args[@]+"${resume_args[@]}"}; then
      break
    fi
  done
}

# A lease without a matching copy record in any local home has no owner left
# to return it, even when the task owns a different copy. On 11 Dec twelve such leases held clean copies whose commits were
# all on preserved branches, and a P0 launch waited on a full pool that no
# archive could relieve. A spawn records its task minutes after it leases, so
# only an older lease is reclaimed, and only a quiet, clean, preserved copy.
archive_reclaim_orphan_lease() ( # <project> <excluded task>
  local project=$1 excluded=$2 project_lock inventory path holder lease task directory head slot
  local min_age=${FM_WORKTREE_ARCHIVE_ORPHAN_AGE:-3600}
  [[ "$min_age" =~ ^[0-9]+$ ]] || min_age=3600
  project_lock=$(fm_treehouse_project_lock_path "$project") || return 1
  fm_lock_try_acquire "$project_lock" || return 75
  trap 'fm_lock_release "$project_lock"' EXIT
  fm_local_firstmate_state_dirs "$STATE" || return 1
  inventory=$(fm_archive_pool "$project") || return 1
  while IFS=$'\t' read -r path holder lease; do
    task=${holder#firstmate:}
    [ "$task" != "$excluded" ] && [[ "$task" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || continue
    for directory in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
      [ -d "$directory" ] && [ -r "$directory" ] || continue 2
    done
    if ! fm_treehouse_pool_slot "$project" "$path" || ! fm_archive_no_other_record "$path" /dev/null; then
      continue
    fi
    fm_treehouse_slot_owner_state "$path" "$task" "$FM_HOME"
    case "$FM_TREEHOUSE_SLOT_OWNER" in
      absent|mine) ;;
      *) [ "$FM_TREEHOUSE_SLOT_OWNER_ID" = "$task" ] || continue ;;
    esac
    [ -z "$(GIT_OPTIONAL_LOCKS=0 git -C "$path" status --porcelain --untracked-files=all 2>/dev/null || printf unreadable)" ] || continue
    head=$(git -C "$path" rev-parse --verify --quiet 'HEAD^{commit}') || continue
    [ -n "$(git -C "$path" for-each-ref --contains "$head" --count=1 --format=x refs/heads refs/tags refs/remotes 2>/dev/null)" ] || continue
    slot=$(fm_archive_slot "$(fm_archive_pool "$project")" "$path") || continue
    jq -e --arg lease "$lease" --arg holder "$holder" '.lease_id == $lease and .lease_holder == $holder' >/dev/null <<< "$slot" ||
      continue
    fm_archive_slot_quiet "$slot" || continue
    (CDPATH='' cd -- "$project" && treehouse return --force --if-lease-id "$lease" "$path") >&2 || continue
    fm_treehouse_slot_owner_release "$path" "$task" "${FM_TREEHOUSE_SLOT_OWNER_HOME:-$FM_HOME}"
    printf 'Returned copy %s, leased to %s without a matching copy record\n' "$path" "$task" >&2
    return 0
  done < <(python3 -B -c '
import datetime, json, re, sys, time
minimum = int(sys.argv[1])
for row in json.load(sys.stdin):
    holder, lease, path = (row.get(key) or "" for key in ("lease_holder", "lease_id", "path"))
    if not (holder.startswith("firstmate:") and lease and path) or row.get("processes") != []:
        continue
    match = re.fullmatch(r"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.\d+)?(Z|[+-]\d\d:\d\d)", row.get("leased_at") or "")
    if not match:
        continue
    leased = datetime.datetime.fromisoformat(match[1] + ("+00:00" if match[2] == "Z" else match[2]))
    if time.time() - leased.timestamp() < minimum:
        continue
    if any(c in "\t\n" for c in holder + lease + path):
        continue
    print(f"{path}\t{holder}\t{lease}")
' "$min_age" <<< "$inventory")
  return 75
)

# On 10 Dec every five-minute sweep spent about 108 s refusing the same five
# parked copies (unread steers, ignored local data), a quarter of the
# processes the machine started, and archived nothing.
archive_refusal_marker() { # <task> [kind]
  printf '%s/worktree-archive-refused%s/%s' "$STATE" "${2:+-$2}" "$1"
}

# Only an unverified head for this task can protect its service delivery.
# Remember the set, so removing the last receipt also triggers another look.
archive_service_inputs() { # <task> <output variable>
  local entry head service_snapshot=services
  for entry in "$STATE/.post-install-continuations/$1-"*.unverified; do
    [ -f "$entry" ] && [ ! -L "$entry" ] || continue
    head=${entry##*/}
    head=${head#"$1-"}
    head=${head%.unverified}
    [[ "$head" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || continue
    service_snapshot+=" $head"
  done
  printf -v "$2" '%s' "$service_snapshot"
}

archive_refusal_stands() { # <task> [marker]
  local task=$1 marker=${2:-} recorded='' input worktree saved='' current='' obstacle=''
  [ -n "$marker" ] || marker=$(archive_refusal_marker "$task")
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  {
    IFS= read -r recorded || return 1
    IFS= read -r saved || saved=''
    IFS= read -r obstacle || obstacle=''
  } < "$marker"
  # Acknowledgement can race the receipt write or share its timestamp.
  # An older generic refusal must not hide new steering on the same path.
  if [ "$marker" = "$STATE/worktree-archive-refused-reconcile/$task" ]; then
    if fm_archive_inbox_clear "$STATE/$task.inbox"; then
      [ "$obstacle" != 'unread steering requires disposition' ] || return 1
    else
      [ "$obstacle" = 'unread steering requires disposition' ] || return 1
    fi
  fi
  if [ -z "$saved" ]; then
    # Old receipts have no service snapshot. Recheck their original input.
    [ ! "$STATE/.post-install-continuations" -nt "$marker" ] || return 1
  else
    archive_service_inputs "$task" current
    [ "$saved" = "$current" ] || return 1
  fi
  [[ "$recorded" =~ ^[0-9]+$ ]] || return 1
  [ "$(( ${sweep_now:-$(date +%s)} - recorded ))" -lt "${FM_WORKTREE_ARCHIVE_REFUSED_RECHECK:-3600}" ] || return 1
  fm_meta_get "$STATE/$task.meta" worktree worktree
  for input in "$STATE/$task.meta" "$STATE/$task.status" "$STATE/$task.parked" \
    "$STATE/$task.inbox" "$STATE/$task.jobs" "$STATE/$task.backlog-close" \
    "$DATA/$task" ${worktree:+"$worktree"}; do
    [ ! "$input" -nt "$marker" ] || return 1
  done
}

archive_refusal_record() { # <task> [kind] [reason]
  local marker temporary services='' reason=${3:-}
  marker=$(archive_refusal_marker "$1" "${2:-}")
  [ -f "$STATE/$1.meta" ] || return 0
  [ -n "${2:-}" ] || [ -n "$(fm_meta_get "$STATE/$1.meta" worktree)" ] || return 0
  mkdir -p "${marker%/*}" || return 0
  temporary=$(mktemp "${marker%/*}/.refused.XXXXXX") || return 0
  archive_service_inputs "$1" services
  if ! date +%s > "$temporary" || ! printf '%s\n%s\n' "$services" "$reason" >> "$temporary" || ! mv -f -- "$temporary" "$marker"; then
    rm -f -- "$temporary"
  fi
}

case "${1:-}" in
  maintain) archive_maintenance; exit $? ;;
  reclaim)
    project=${2:?project required}; excluded=${3:?excluded task required}
    candidates=$(archive_candidates "$project" "$excluded" '' parked) || exit 1
    while IFS=$'\t' read -r epoch task; do
      [ -n "$task" ] || continue
      fm_archive_inbox_clear "$STATE/$task.inbox" || continue
      rc=0
      archive_try_preserving_close "$task" parked "$project" || rc=$?
      case "$rc" in 0) exit 0 ;; 76) exit 75 ;; esac
      if archive_try_task "$task" "$epoch" "$project" parked; then exit 0; fi
    done <<< "$candidates"
    rc=0
    archive_reconcile "$project" "$excluded" || rc=$?
    case "$rc" in 0) exit 0 ;; 76) exit 75 ;; esac
    exec bash "$0" oldest "$project" "$excluded"
    ;;
  sweep)
    project=; excluded=
    sweep_lock="$STATE/.worktree-archive-sweep.lock"
    fm_lock_try_acquire "$sweep_lock" || exit 75
    trap 'fm_lock_release "$sweep_lock"' EXIT
    # Exclude unchanged refusals before the per-copy Git and filesystem scan.
    # A locked single-task recheck and a pool-full request never use this list.
    sweep_now=$(date +%s)
    for marker in "$STATE"/worktree-archive-refused/*; do
      task=${marker##*/}
      [[ "$task" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || continue
      [ -f "$STATE/$task.meta" ] && [ ! -L "$STATE/$task.meta" ] || continue
      archive_refusal_stands "$task" "$marker" || continue
      # Bound the argument even on a home with thousands of old records.
      # Excess refusals are still checked in the candidate loop below.
      [ "${#excluded}" -lt 65536 ] || break
      excluded+="$task"$'\n'
    done
    unset sweep_now
    ;;
  oldest) project=${2:?project required}; excluded=${3:-} ;;
  *) printf 'usage: fm-worktree-archive.sh sweep | oldest <project> [<exclude-task>] | reclaim <project> <exclude-task> | maintain\n' >&2; exit 2 ;;
esac
if [ "${1:-}" = oldest ]; then
  rc=0
  archive_reclaim_orphan_lease "$project" "$excluded" || rc=$?
  [ "$rc" != 0 ] || exit 0
fi
candidates=$(archive_candidates "$project" "$excluded") || exit 1
[ -n "$candidates" ] || exit 75
provider_help=$(treehouse return --help 2>&1) || exit 75
case "$provider_help" in
  *--if-lease-id*) ;;
  *) printf 'deferred: Treehouse cannot bind return to the saved lease identity\n' >&2; exit 75 ;;
esac
for marker in "$STATE"/worktree-archive-refused/* "$STATE"/worktree-archive-refused-reconcile/*; do
  [ -f "$marker" ] && [ ! -f "$STATE/${marker##*/}.meta" ] && rm -f -- "$marker"
done
while IFS=$'\t' read -r epoch task; do
  [ -n "$task" ] || continue
  if [ "${1:-}" = sweep ] && archive_refusal_stands "$task"; then continue; fi
  rc=0
  archive_try_task "$task" "$epoch" "$project" || rc=$?
  if [ "$rc" = 0 ]; then
    rm -f -- "$(archive_refusal_marker "$task")"
    exit 0
  fi
  [ "${1:-}" != sweep ] || [ "$rc" = 75 ] || archive_refusal_record "$task"
done <<< "$candidates"
exit 75
