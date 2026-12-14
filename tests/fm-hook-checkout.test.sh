#!/usr/bin/env bash
# Hook entries stand down in a task checkout whose rebase left them conflicted.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-hook-checkout)

git_in() {  # <dir> <git args...>
  local dir=$1; shift
  git -C "$dir" -c user.name=Test -c user.email=test@example.invalid "$@"
}

# A main checkout with the real pretool entry and its library, and a branch
# whose header edit conflicts with the main line's.
make_conflicting_repo() {  # <dir>
  local repo=$1
  mkdir -p "$repo/bin"
  cp "$ROOT/bin/fm-pretool-check.sh" "$ROOT/bin/fm-hook-checkout-lib.sh" "$repo/bin/"
  git_in "$repo" init -q -b main && git_in "$repo" add bin && git_in "$repo" commit -qm base
  git_in "$repo" checkout -qb side
  sed -i.bak 's/^# One PreToolUse review.*/# One PreToolUse review, side edit./' "$repo/bin/fm-pretool-check.sh"
  rm -f "$repo/bin/fm-pretool-check.sh.bak"
  git_in "$repo" commit -qam side
  git_in "$repo" checkout -q main
  sed -i.bak 's/^# One PreToolUse review.*/# One PreToolUse review, main edit./' "$repo/bin/fm-pretool-check.sh"
  rm -f "$repo/bin/fm-pretool-check.sh.bak"
  git_in "$repo" commit -qam main
}

run_entry() {  # <checkout>; prints the exit status and any output
  local rc=0 out
  out=$(printf '%s' '{"tool_name":"Bash","tool_input":{"command":"git status"}}' |
    "$1/bin/fm-pretool-check.sh" 2>&1) || rc=$?
  printf 'rc=%s %s' "$rc" "$out"
}

test_conflicted_task_checkout_stands_down() {
  local repo=$TMP_ROOT/repo task=$TMP_ROOT/task home=$TMP_ROOT/home out
  make_conflicting_repo "$repo"
  git_in "$repo" worktree add -q "$task" side || fail 'could not add the task checkout'
  ! git_in "$task" rebase -q main >/dev/null 2>&1 || fail 'the fixture rebase did not conflict'
  grep -q '^<<<<<<< ' "$task/bin/fm-pretool-check.sh" || fail 'the entry has no conflict markers'
  out=$(run_entry "$task")
  [ "$out" = 'rc=0 ' ] || fail "a conflicted task checkout's hook did not stand down: $out"
  # A marked secondmate home runs its own primary and keeps its guards.
  git_in "$repo" worktree add -q --detach "$home" side || fail 'could not add the home checkout'
  touch "$home/.fm-secondmate-home" || fail 'could not mark the home'
  ! git_in "$home" rebase -q main >/dev/null 2>&1 || fail 'the home rebase did not conflict'
  grep -q '^<<<<<<< ' "$home/bin/fm-pretool-check.sh" || fail 'the home entry has no conflict markers'
  out=$(run_entry "$home")
  [ "$out" != 'rc=0 ' ] || fail 'a marked secondmate home stood down'
  # The primary checkout keeps its guards through its own conflict.
  ! git_in "$repo" merge -q side >/dev/null 2>&1 || fail 'the primary merge did not conflict'
  grep -q '^<<<<<<< ' "$repo/bin/fm-pretool-check.sh" || fail 'the primary entry has no conflict markers'
  out=$(run_entry "$repo")
  [ "$out" != 'rc=0 ' ] || fail 'a conflicted primary checkout stood down'
  pass 'a task checkout whose rebase conflicted a hook entry stands down; homes keep their guards'
}

test_every_registered_entry_is_guarded() {
  local entry missing=''
  while IFS= read -r entry; do
    sed -n 3p "$ROOT/bin/$entry" | grep -q 'fm_hook_conflicted_task_checkout && exit 0' || missing="$missing $entry"
  done < <(jq -r '.hooks[][]?.hooks[]?.command' "$ROOT/.codex/hooks.json" "$ROOT/.claude/settings.json" |
    grep -oE 'bin/fm-[a-z0-9-]+\.sh' | sed 's#^bin/##' | sort -u)
  [ -z "$missing" ] || fail "hook entries without the conflicted-checkout guard on line 3:$missing"
  pass 'every registered hook entry checks for a conflicted task checkout before its header'
}

if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
  exit $?
fi
test_conflicted_task_checkout_stands_down
test_every_registered_entry_is_guarded
