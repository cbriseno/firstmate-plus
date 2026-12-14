# shellcheck shell=bash
# Hook entries are tracked, so a task worker that changes Firstmate itself runs
# them from its own linked checkout, where each one stands down. A rebase or
# merge there can leave conflict markers in an entry or in a library it
# sources, and Bash then fails with status 2 before that check: harnesses read
# status 2 as a refusal, so the worker can no longer run a tool or end a turn.
# On 9 Dec a worker that rebased its hook changes stayed blocked for hours.
#
# Each hook entry sources this file on its second line, before any text a
# merge is likely to touch, and exits 0 when this returns 0. It matches only
# an unmarked linked checkout whose Git operation left unmerged paths under
# bin/. A primary checkout and a marked secondmate home keep their guards.

fm_hook_conflicted_task_checkout() {
  local root=${BASH_SOURCE[0]%/*}/.. line='' gitdir
  [ -f "$root/.git" ] && [ ! -e "$root/.fm-secondmate-home" ] || return 1
  IFS= read -r line < "$root/.git" 2>/dev/null || return 1
  case "$line" in gitdir:*/worktrees/*) ;; *) return 1 ;; esac
  gitdir=${line#gitdir: }
  case "$gitdir" in /*) ;; *) gitdir=$root/$gitdir ;; esac
  [ -d "$gitdir/rebase-merge" ] || [ -d "$gitdir/rebase-apply" ] || [ -f "$gitdir/MERGE_HEAD" ] ||
    [ -f "$gitdir/CHERRY_PICK_HEAD" ] || [ -f "$gitdir/REVERT_HEAD" ] || return 1
  [ -n "$(GIT_OPTIONAL_LOCKS=0 git -C "$root" ls-files --unmerged -- bin 2>/dev/null)" ]
}
