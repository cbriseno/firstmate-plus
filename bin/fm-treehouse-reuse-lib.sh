#!/usr/bin/env bash
# Read-only checks shared by exhaustion diagnosis and the explicit recycler.
# Callers source fm-wake-lib.sh, fm-backend.sh and fm-secondmate-registry-lib.sh.

# Treehouse owns platform-specific process discovery. Missing lease or process
# information is unknown, even when older releases say a slot is available.
fm_treehouse_inventory() { # <project>
  local listing
  listing=$( (cd "$1" && treehouse status --json) 2>/dev/null) || return 1
  python3 -c '
import collections
import json
import sys

def field(value):
    return isinstance(value, str) and not any(ord(c) < 32 for c in value)

try:
    rows = json.load(sys.stdin)
    if not isinstance(rows, list):
        sys.exit(1)
    paths = collections.Counter(row.get("path") for row in rows)
    for row in rows:
        path, name, status = (row.get(key) for key in ("path", "name", "status"))
        if not field(path) or not path.startswith("/") or paths[path] != 1:
            sys.exit(1)
        name = name if field(name) and name else path
        status = status if field(status) and status else "unknown"
        reason = []
        lease = row.get("lease_id")
        if field(lease) and lease:
            holder = row.get("lease_holder")
            reason.append("leased to " + (holder if field(holder) and holder else "unknown holder"))
        elif lease != "" and not ("lease_id" in row and lease is None):
            reason.append("lease state unknown")
        processes = row.get("processes")
        if not isinstance(processes, list):
            reason.append("process state unknown")
        elif processes:
            reason.append("processes present")
        print("\x1f".join((path, name, status, "; ".join(reason))))
except (ValueError, TypeError, AttributeError):
    sys.exit(1)
' <<< "$listing"
}

fm_treehouse_reuse_reason() { # <short reason>
  FM_TREEHOUSE_REUSE_REASON="${FM_TREEHOUSE_REUSE_REASON:+$FM_TREEHOUSE_REUSE_REASON; }$1"
}

# Check Firstmate ownership/context and Git preservation independently of
# Treehouse availability. A linked slot shares refs with the project; it still
# needs its own git dir and top-level to keep the primary checkout out of scope.
# shellcheck disable=SC2034 # Result variables are used by the sourcing caller.
fm_treehouse_reuse_check() { # <project> <slot> <state-dir>
  local project=$1 slot=$2 state=$3 directory meta field recorded owner top gitdir common changes head refs
  FM_TREEHOUSE_REUSE_REASON=
  FM_TREEHOUSE_REUSE_OWNER=
  FM_TREEHOUSE_REUSE_CLEAN=0
  if ! fm_treehouse_pool_slot "$project" "$slot"; then
    fm_treehouse_reuse_reason 'managed slot identity unverified'
  else
    fm_treehouse_slot_owner_state "$slot" ''
    case "$FM_TREEHOUSE_SLOT_OWNER" in
      other)
        FM_TREEHOUSE_REUSE_OWNER="Firstmate owner $FM_TREEHOUSE_SLOT_OWNER_ID"
        fm_treehouse_reuse_reason "$FM_TREEHOUSE_REUSE_OWNER" ;;
      unsafe) fm_treehouse_reuse_reason 'Firstmate owner marker unreadable' ;;
    esac
  fi
  if [ -z "$FM_TREEHOUSE_REUSE_OWNER" ]; then
    if [ -z "$state" ] || ! fm_local_firstmate_state_dirs "$state"; then
      fm_treehouse_reuse_reason "Firstmate task context unknown"
    else
      for directory in "${FM_LOCAL_FIRSTMATE_STATES[@]}"; do
        if [ -e "$directory" ] && { [ ! -d "$directory" ] || [ ! -r "$directory" ] || [ ! -x "$directory" ]; }; then
          fm_treehouse_reuse_reason "Firstmate task context unreadable"
          break
        fi
        for meta in "$directory"/*.meta; do
          [ -e "$meta" ] || [ -L "$meta" ] || continue
          if [ ! -f "$meta" ] || [ -L "$meta" ] || [ ! -r "$meta" ]; then
            fm_treehouse_reuse_reason "Firstmate task context unreadable"
            break 2
          fi
          for field in worktree home archive_restore_worktree; do
            recorded=$(fm_meta_get "$meta" "$field")
            [ -n "$recorded" ] && [ "$recorded" -ef "$slot" ] || continue
            owner=${meta##*/}
            FM_TREEHOUSE_REUSE_OWNER="Firstmate task record ${owner%.meta}"
            fm_treehouse_reuse_reason "$FM_TREEHOUSE_REUSE_OWNER"
            break 3
          done
        done
      done
    fi
  fi
  if ! { top=$(git -C "$slot" rev-parse --show-toplevel 2>/dev/null) &&
    gitdir=$(git -C "$slot" rev-parse --absolute-git-dir 2>/dev/null) &&
    common=$(git -C "$project" rev-parse --path-format=absolute --git-common-dir 2>/dev/null); }; then
    fm_treehouse_reuse_reason 'worktree isolation unverified'
    return 1
  fi
  if [ ! "$slot" -ef "$top" ] || [ "$slot" -ef "$project" ] || [ "$gitdir" -ef "$common" ]; then
    fm_treehouse_reuse_reason 'primary or non-isolated checkout'
    return 1
  fi
  if ! changes=$(GIT_OPTIONAL_LOCKS=0 git -C "$slot" status --porcelain --untracked-files=all 2>/dev/null); then
    fm_treehouse_reuse_reason 'worktree status unreadable'
  elif [ -n "$changes" ]; then
    fm_treehouse_reuse_reason 'uncommitted changes'
  else
    FM_TREEHOUSE_REUSE_CLEAN=1
  fi
  if ! head=$(git -C "$slot" rev-parse --verify 'HEAD^{commit}' 2>/dev/null); then
    fm_treehouse_reuse_reason 'HEAD unreadable'
  elif ! refs=$(git -C "$slot" for-each-ref --contains "$head" --format='%(refname)' refs/heads refs/tags refs/remotes 2>/dev/null); then
    fm_treehouse_reuse_reason "preserving refs for HEAD $head unreadable"
  elif [ -z "$refs" ]; then
    fm_treehouse_reuse_reason "HEAD $head has no preserving ref"
  fi
  [ -z "$FM_TREEHOUSE_REUSE_REASON" ]
}
