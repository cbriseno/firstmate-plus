#!/usr/bin/env bash
# Local integration branch used by sync and landed-work checks.
# Project Git config firstmate.localBranch overrides the conventional local branch.
fm_local_integration_branch() {
  local branch
  branch=$(git -C "$1" config --get firstmate.localBranch) || branch=local
  git check-ref-format "refs/heads/$branch" >/dev/null 2>&1 || return 1
  printf '%s\n' "$branch"
}

# Exact local ancestry is independent of the harness and works on older Git.
fm_local_head_in_base() {  # <git-directory> <base-branch> [tip-ref, default HEAD]
  [ -n "$1" ] && [ -d "$1" ] && [ -n "$2" ] &&
    git -C "$1" merge-base --is-ancestor "${3:-HEAD}" "refs/heads/$2" 2>/dev/null
}

# A clean merge that introduces no change proves HEAD's content is integrated,
# including rewritten or squashed commits. Shared by auto-close and teardown;
# conflicts and inspection failures remain inconclusive.
fm_local_content_in_ref() {  # <worktree> <integration-ref> [source, default HEAD]
  local wt=$1 ref=$2 source=${3:-HEAD} default_tree merged_tree
  default_tree=$(git -C "$wt" rev-parse --quiet --verify "$ref^{tree}" 2>/dev/null) || return 1
  merged_tree=$(git -C "$wt" merge-tree --write-tree "$ref" "$source" 2>/dev/null) || return 1
  merged_tree=${merged_tree%%$'\n'*}
  [ "$merged_tree" = "$default_tree" ]
}

# An assigned local-only ship task lands on the project's default local ref.
# Its public tracking branch can be a different history. Accept the local
# base only for this exact checkout, owner and branch, and only for routine
# developer checks. Callers retain their ordinary base when proof is absent.
fm_task_local_check_base() {  # <checkout>
  local root=$1 task=${FM_TASK_ID:-${FM_LOAD_ROOT_TASK:-}} state meta key value
  local kind='' mode='' wt='' branch='' project='' base='' remote='' common='' current=''
  [ "${FM_TEST_PUBLISH:-0}" != 1 ] && [ "${CI:-}" != true ] &&
    [ "${GITHUB_ACTIONS:-}" != true ] || return 1
  case "$task" in ''|.*|*/*|*[!a-zA-Z0-9_.-]*) return 1 ;; esac
  state=${FM_STATE_OVERRIDE:-${FM_HOME:+$FM_HOME/state}}
  [ -n "$state" ] || return 1
  meta=$state/$task.meta
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 1
  while IFS='=' read -r key value; do
    case "$key" in
      kind) kind=$value ;;
      mode) mode=$value ;;
      worktree) wt=$value ;;
      branch) branch=$value ;;
      project) project=$value ;;
      base_branch) base=$value ;;
    esac
  done < "$meta"
  [ "$kind" = ship ] && [ "$mode" = local-only ] && [ -z "$base" ] &&
    [ -n "$branch" ] && [ "$branch" != main ] && [ "$root" -ef "$wt" ] &&
    [ -d "$project" ] && [ ! "$root" -ef "$project" ] || return 1
  current=$(git -C "$root" symbolic-ref -q HEAD 2>/dev/null) || return 1
  [ "$current" = "refs/heads/$branch" ] || return 1
  common=$(git -C "$root" rev-parse --git-common-dir 2>/dev/null) || return 1
  case "$common" in /*) ;; *) common="$root/$common" ;; esac
  [ "$common" -ef "$project/.git" ] || return 1
  remote=$(git -C "$root" symbolic-ref -q refs/remotes/origin/HEAD 2>/dev/null) || remote=
  [ -z "$remote" ] || [ "$remote" = refs/remotes/origin/main ] || return 1
  git -C "$root" merge-base refs/heads/main HEAD >/dev/null 2>&1 || return 1
  printf '%s\n' refs/heads/main
}
