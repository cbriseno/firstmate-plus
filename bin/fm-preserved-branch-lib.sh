#!/usr/bin/env bash
# Conservative close records the repository, local branch and verified tip in
# data/<id>/preserved-branch.json. Spawn reads it before allocating a new copy.
# A save survives queue/worktree transitions and can be written again by a
# later conservative close of the same task.

fm_preserved_branch_record() { # <task-data-dir> <project> <branch> <head> <spawn-gen> [scout disposition]
  local dir=$1 project=$2 branch=$3 head=$4 common tmp record="$1/preserved-branch.json"
  common=$(git -C "$project" rev-parse --path-format=absolute --git-common-dir) || return 1
  [ ! -L "$dir" ] && mkdir -p "$dir" || return 1
  [ ! -L "$record" ] && { [ ! -e "$record" ] || [ -f "$record" ]; } || return 1
  tmp=$(umask 077; mktemp "$dir/.preserved-branch.XXXXXX") || return 1
  if ! jq -cn --arg repo "$common" --arg branch "$branch" --arg head "$head" --arg gen "$5" --arg result "${6:-}" \
    '{schema:"fm-preserved-branch.v1", repo:$repo, branch:$branch, head:$head, spawn_gen:$gen}
     + (if $result == "" then {} else {scout_disposition:$result} end)' >"$tmp" ||
    ! mv -f -- "$tmp" "$record"; then
    rm -f -- "$tmp"
    return 1
  fi
}

fm_preserved_branch_read() { # <record> <project>; sets SAVED_BRANCH, SAVED_HEAD and SAVED_SPAWN_GEN
  local record=$1 project=$2 common fields repo
  [ -f "$record" ] && [ ! -L "$record" ] || return 1
  common=$(git -C "$project" rev-parse --path-format=absolute --git-common-dir) || return 1
  fields=$(jq -ers '
    if length == 1 and (.[0] | .schema == "fm-preserved-branch.v1"
        and (.repo | type == "string" and startswith("/") and (explode | all(. >= 32 and . != 127)))
        and (.branch | type == "string" and length > 0 and (explode | all(. >= 32 and . != 127)))
        and (.head | type == "string" and test("^([0-9a-f]{40}|[0-9a-f]{64})$"))
        and (.spawn_gen | type == "string" and (explode | all(. >= 32 and . != 127))))
    then .[0] | [.repo, .branch, .head, .spawn_gen] | join("\t")
    else error("invalid preserved-branch record") end
  ' "$record") || return 1
  # shellcheck disable=SC2034 # SAVED_HEAD and SAVED_SPAWN_GEN are outputs for callers.
  IFS=$'\t' read -r repo SAVED_BRANCH SAVED_HEAD SAVED_SPAWN_GEN <<< "$fields"
  [[ "$repo" -ef "$common" ]] && git check-ref-format "refs/heads/$SAVED_BRANCH"
}

# An exact local branch ref only. A same-named tag or remote branch cannot
# stand in for it, and a symbolic branch alias has a different commit owner.
fm_preserved_branch_tip() { # <project> <branch>
  local project=$1 ref="refs/heads/$2"
  if git -C "$project" symbolic-ref -q "$ref" >/dev/null 2>&1; then
    return 1
  fi
  git -C "$project" rev-parse --verify --quiet "$ref^{commit}"
}
