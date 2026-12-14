#!/usr/bin/env bash
# Diagnose Treehouse exhaustion without changing a slot.
# Usage: fm-treehouse-diagnose.sh <project-directory> [<state-directory>]
# The final line is the concise reason carried by automatic dispatch to its owner.
set -u
project=${1:?usage: fm-treehouse-diagnose.sh <project-directory> [<state-directory>]}
state=${2:-${FM_STATE_OVERRIDE:-${FM_HOME:+$FM_HOME/state}}}
script_dir=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=bin/fm-wake-lib.sh
. "$script_dir/fm-wake-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$script_dir/fm-backend.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$script_dir/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-treehouse-reuse-lib.sh
. "$script_dir/fm-treehouse-reuse-lib.sh"

branch_diagnosis() { # <slot>
  local ref base
  ref=$(git -C "$project" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null) || return 0
  base=${ref#origin/}
  git -C "$slot" symbolic-ref --quiet HEAD >/dev/null 2>&1 || return 0
  git -C "$slot" rev-parse --verify --quiet "$ref^{commit}" >/dev/null || return 0
  git -C "$slot" rev-parse --verify --quiet "refs/heads/$base^{commit}" >/dev/null || return 0
  git -C "$slot" merge-base --is-ancestor HEAD "$ref" 2>/dev/null && return 0
  if git -C "$slot" merge-base --is-ancestor HEAD "refs/heads/$base" 2>/dev/null; then
    printf 'branch integrated into local %s but absent from %s' "$base" "$ref"
  else
    printf 'branch absent from both local %s and %s' "$base" "$ref"
  fi
}

if ! rows=$(fm_treehouse_inventory "$project"); then
  # The older table still supports the branch comparison, but has no reliable
  # indication of lease or process state for a safe-return assessment.
  if table=$( (cd "$project" && treehouse status) 2>/dev/null); then
    while IFS= read -r slot; do
      [ -n "$slot" ] || continue
      changes=$(GIT_OPTIONAL_LOCKS=0 git -C "$slot" status --porcelain 2>/dev/null) || continue
      [ -z "$changes" ] || continue
      reason=$(branch_diagnosis "$slot")
      [ -z "$reason" ] || printf '  %s: %s\n' "$slot" "$reason"
    done < <(printf '%s\n' "$table" | awk '$2 == "available" { sub(/^[^[:space:]]+[[:space:]]+available[[:space:]]+/, ""); print }')
  fi
  printf '%s\n' 'error: Treehouse pool exhausted; lease and process inventory unavailable, so reuse could not be verified'
  exit 0
fi

printf '%s\n' 'Treehouse pool inventory (snapshot):'
candidate=
blocker=
priority=0
while IFS=$'\x1f' read -r slot name status activity; do
  [ -n "$slot" ] || continue
  fm_treehouse_reuse_check "$project" "$slot" "$state" || true
  reason=$FM_TREEHOUSE_REUSE_REASON
  if [ "$status" = available ]; then
    if [ "$FM_TREEHOUSE_REUSE_CLEAN" = 1 ]; then
      branch=$(branch_diagnosis "$slot")
    else
      branch=
    fi
    if [ -z "$activity" ] && [ -z "$reason" ]; then
      [ -n "$candidate" ] || candidate=$name
      reason='candidate for supervised return'
    else
      # Apparent availability masking protected work is more actionable than
      # any number of expected leases elsewhere in the pool.
      rank=2
      [ -z "$FM_TREEHOUSE_REUSE_OWNER" ] || rank=3
      if [ "$rank" -gt "$priority" ]; then
        blocker="slot $name: ${reason:-$activity}"
        priority=$rank
      fi
    fi
    [ -z "$branch" ] || reason="${reason:+$reason; }$branch"
  else
    activity="status=$status${activity:+; $activity}"
    if [ "$priority" -eq 0 ]; then
      blocker="slot $name reports $activity${FM_TREEHOUSE_REUSE_OWNER:+; $FM_TREEHOUSE_REUSE_OWNER}"
      priority=1
    fi
  fi
  printf '  %s: %s\n' "$slot" "$activity${activity:+${reason:+; }}$reason"
done <<< "$rows"
summary=${blocker:-no usable slot in the inventory}
if [ -n "$candidate" ]; then
  summary="slot $candidate is a candidate for supervised return"
  [ "$priority" -lt 2 ] || summary="$blocker; $summary"
fi
printf 'error: Treehouse pool exhausted; %s\n' "$summary"
