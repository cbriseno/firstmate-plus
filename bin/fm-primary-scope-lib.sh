#!/usr/bin/env bash
# Shared marker-or-plain-checkout predicate for tracked hooks that must act only
# in a genuine firstmate primary home.
# This file is sourced by hook entrypoints and has no side effects on source.
# fm_primary_root_matches is split out so a caller can confirm primary-home
# identity before its gitignored state dir exists, such as to create it.

# Return 0 when $1 carries a genuine secondmate-home marker.
fm_root_is_secondmate_home() {
  local marker="$1/.fm-secondmate-home" id LC_ALL=C
  [ -L "$marker" ] && return 1
  [ -f "$marker" ] || return 1
  IFS= read -r id < "$marker" 2>/dev/null || return 1
  id=${id//[[:space:]]/}
  [ -n "$id" ] || return 1
  case "$id" in
    *[!A-Za-z0-9._-]*) return 1 ;;
  esac
  return 0
}

# Return 0 when $1 is a genuine primary root, regardless of whether its state
# dir exists yet. A valid secondmate marker force-includes a linked secondmate
# home. Otherwise only a plain checkout is primary, never a linked task
# worktree.
fm_primary_root_matches() {
  local root=$1 dirs line='' common=''
  if ! fm_root_is_secondmate_home "$root"; then
    # A linked worktree, the shape every task worker gets, names its own
    # gitdir, whose commondir names the shared one two levels up: git would
    # report two different directories, so it is not primary without starting
    # git. Anything else, or a Git variable that could redirect discovery,
    # asks git.
    if [ -f "$root/.git" ] && [ ! -L "$root/.git" ] && [ -z "${GIT_DIR:-}${GIT_COMMON_DIR:-}" ] &&
      IFS= read -r line < "$root/.git" 2>/dev/null; then
      case "$line" in
        'gitdir: '/*/worktrees/?*)
          IFS= read -r common 2>/dev/null < "${line#gitdir: }/commondir" || :
          [ "$common" != ../.. ] || return 1
          ;;
      esac
    fi
    # One git reports both directories, each on its own line.
    dirs=$(git -C "$root" rev-parse --git-dir --git-common-dir 2>/dev/null) || return 1
    case "$dirs" in *$'\n'*) ;; *) return 1 ;; esac
    [ "${dirs%%$'\n'*}" = "${dirs#*$'\n'}" ] || return 1
  fi
  [ -f "$root/AGENTS.md" ] || return 1
  [ -d "$root/bin" ] || return 1
}

# Return 0 when $1 is a genuine primary root whose effective state dir $2
# already exists.
fm_primary_scope_matches() {
  local root=$1 state=$2
  fm_primary_root_matches "$root" && [ -d "$state" ]
}
