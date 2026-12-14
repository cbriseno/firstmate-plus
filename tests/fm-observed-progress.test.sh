#!/usr/bin/env bash
# bin/fm-observed-progress.py observes declared deliverables. Its --tasks mode
# answers every task record in one process and must agree with the per-task
# form, read each record as fm_meta_get does, and skip what the watcher skips.
set -u
# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

OBSERVE="$ROOT/bin/fm-observed-progress.py"
TMP_ROOT=$(fm_test_tmproot fm-observed-progress)
state=$TMP_ROOT/state data=$TMP_ROOT/data
mkdir -p "$state" "$data" "$TMP_ROOT/wt-a" "$TMP_ROOT/wt-old"

declare_progress() {  # <task> <deliverables-json>
  mkdir -p "$data/$1"
  printf '{"presentation":{"phase":"implementation","progress":{"deliverables":%s}}}\n' "$2" \
    > "$data/$1/presentation.json"
}

# alpha: a worktree deliverable; its record names an older worktree first and
# the last worktree= wins, as in fm_meta_get.
printf 'kind=ship\nworktree=%s\nworktree=%s\n' "$TMP_ROOT/wt-old" "$TMP_ROOT/wt-a" > "$state/alpha.meta"
printf 'first\n' > "$TMP_ROOT/wt-a/result.txt"
declare_progress alpha '[{"root":"worktree","path":"result.txt"}]'
# beta: a data deliverable that does not exist yet.
printf 'kind=scout\n' > "$state/beta.meta"
declare_progress beta '[{"root":"data","path":"report.md"}]'
# gamma: a host task with no declaration.
printf 'kind=host\n' > "$state/gamma.meta"
# Records the watcher does not observe.
printf 'kind=secondmate\n' > "$state/delta.meta"
printf 'kind=ship\n' > "$state/bad name.meta"

batch=$(python3 "$OBSERVE" --tasks "$state" "$data") || fail 'batch observation failed'
[ "$(printf '%s\n' "$batch" | cut -f1 | tr '\n' ' ')" = 'alpha beta gamma ' ] \
  || fail "batch observed the wrong records: $(printf '%s' "$batch" | tr '\t\n' ': ')"
for task in alpha beta gamma; do
  wt=
  [ "$task" != alpha ] || wt=$TMP_ROOT/wt-a
  single=$(python3 "$OBSERVE" "$data/$task/presentation.json" "$wt" "$data/$task")
  [ "$(printf '%s\n' "$batch" | awk -F '\t' -v t="$task" '$1 == t {print $2}')" = "$single" ] \
    || fail "batch and single observations of $task disagree"
done
[ "$(printf '%s\n' "$batch" | awk -F '\t' '$1 == "gamma" {print $2}')" = unknown ] \
  || fail 'an undeclared task was not unknown'
before=$(printf '%s\n' "$batch" | awk -F '\t' '$1 == "alpha" {print $2}')
printf 'second\n' > "$TMP_ROOT/wt-a/result.txt"
after=$(python3 "$OBSERVE" --tasks "$state" "$data" | awk -F '\t' '$1 == "alpha" {print $2}')
[ "$before" != "$after" ] && [ "$after" != unknown ] || fail 'a changed deliverable did not change the observation'
pass 'one process observes every task as the per-task form does'
