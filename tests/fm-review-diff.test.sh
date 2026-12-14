#!/usr/bin/env bash
# Tests for bin/fm-review-diff.sh: when a task has an open PR recorded in meta,
# the review diff must compare the authoritative base against a freshly fetched
# PR head, not a stale local branch or a stale recorded pr_head= left behind
# after no-mistakes fix rounds push to the PR.
#
# Matrix:
#   (a) pr= + reachable pr_head=, no remote pull ref -> offline fallback to recorded SHA
#   (b) pr= without pr_head= -> fetch refs/pull/<n>/head and diff that
#   (c) pr= absent -> unchanged worktree-branch diff
#   (d) pr= present but PR head unreachable -> fallback to local branch + warning
#   (e) pr= + STALE recorded pr_head= + newer remote pull head -> must use fetched head
#       (this is the class that bit reviewers holding merges over "missing" fixes)
#   (f) meta records branch=<custom-prefix> -> the recorded ship branch is
#       reviewed even when the worktree HEAD has moved off it
#   (g) meta records a corrupt branch= -> refused, never silently reviewed as
#       the moved worktree HEAD
#   (h) meta records base_branch= -> the diff is against origin/<base_branch>,
#       so the base branch's own commits never appear as task changes
#   (i) pr= forgejo /pulls/<n> URL with a reachable refs/pull/<n>/head -> the
#       same live fetched-head review as GitHub
#   (j) pr= forgejo URL whose repo is literally named pulls -> the LAST
#       /pulls/ segment names the number, never an earlier one
#   (k) pr= forgejo URL with no remote pull ref -> offline fallback to a
#       recorded pr_head=
#   (l) interface migration -> find unchanged consumers in the reviewed tree,
#       then verify repaired consumers and an old interface that still works
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

REVIEW_DIFF="$ROOT/bin/fm-review-diff.sh"
TMP_ROOT=$(fm_test_tmproot fm-review-diff-tests)

make_case() {
  local name=$1 case_dir
  case_dir="$TMP_ROOT/$name"
  mkdir -p "$case_dir/state"

  git init -q --bare "$case_dir/origin.git"
  git -C "$case_dir/origin.git" symbolic-ref HEAD refs/heads/main
  git clone -q "$case_dir/origin.git" "$case_dir/_seed" 2>/dev/null
  printf 'base\n' > "$case_dir/_seed/feature.txt"
  git -C "$case_dir/_seed" add feature.txt
  git -C "$case_dir/_seed" -c user.email=t@t -c user.name=t commit -qm "origin baseline"
  git -C "$case_dir/_seed" push -q origin main
  rm -rf "$case_dir/_seed"

  git clone -q "$case_dir/origin.git" "$case_dir/project"
  git -C "$case_dir/project" remote set-head origin main 2>/dev/null || true
  git -C "$case_dir/project" worktree add -q -b fm/task-x1 "$case_dir/wt" main

  touch "$case_dir/state/.last-watcher-beat"
  printf '%s\n' "$case_dir"
}

write_task_meta() {
  local case_dir=$1
  shift
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=fm-task-x1" \
    "worktree=$case_dir/wt" \
    "project=$case_dir/project" \
    "$@"
}

stale_and_pr_commits() {
  local case_dir=$1
  printf 'stale-local\n' > "$case_dir/wt/feature.txt"
  git -C "$case_dir/wt" add feature.txt
  git -C "$case_dir/wt" commit -qm "stale local branch"

  git -C "$case_dir/wt" checkout -q -b pr-head-tmp
  printf 'pr-fixed\n' > "$case_dir/wt/feature.txt"
  git -C "$case_dir/wt" add feature.txt
  git -C "$case_dir/wt" commit -qm "pipeline fix on PR"
  PR_SHA=$(git -C "$case_dir/wt" rev-parse HEAD)

  git -C "$case_dir/wt" checkout -q fm/task-x1
}

run_review_diff() {
  local case_dir=$1
  shift
  FM_ROOT_OVERRIDE="$ROOT" \
  FM_STATE_OVERRIDE="$case_dir/state" \
    "$REVIEW_DIFF" "$@"
}

test_pr_meta_uses_pr_head_not_stale_local() {
  local case_dir out
  case_dir=$(make_case pr-head-sha)
  stale_and_pr_commits "$case_dir"
  # No remote pull ref: fetch fails, recorded pr_head is the offline fallback.
  write_task_meta "$case_dir" \
    "pr=https://github.com/example/repo/pull/9" \
    "pr_head=$PR_SHA"

  out=$(run_review_diff "$case_dir" task-x1 2> "$case_dir/stderr")

  assert_contains "$out" '+pr-fixed' "pr-head-sha: diff should show the PR head content"
  assert_not_contains "$out" 'stale-local' "pr-head-sha: diff must not use the stale local branch"
  assert_not_contains "$(cat "$case_dir/stderr")" 'warning: PR head unavailable' \
    "pr-head-sha: should not warn when recorded pr_head is reachable offline"
  pass "fm-review-diff falls back to recorded pr_head when pull head cannot be fetched"
}

test_stale_recorded_pr_head_loses_to_fetched_pull_head() {
  local case_dir out stale_sha
  case_dir=$(make_case stale-recorded)
  stale_and_pr_commits "$case_dir"
  stale_sha=$(git -C "$case_dir/wt" rev-parse fm/task-x1)
  # Remote PR head is newer (pipeline fix); meta still points at the older local tip.
  git -C "$case_dir/wt" push -q origin "pr-head-tmp:refs/pull/9/head"
  write_task_meta "$case_dir" \
    "pr=https://github.com/example/repo/pull/9" \
    "pr_head=$stale_sha"

  out=$(run_review_diff "$case_dir" task-x1 2> "$case_dir/stderr")

  assert_contains "$out" '+pr-fixed' \
    "stale-recorded: diff must show the fetched PR head, not the recorded stale SHA"
  assert_not_contains "$out" 'stale-local' \
    "stale-recorded: diff must not use the stale local/recorded content"
  assert_not_contains "$(cat "$case_dir/stderr")" 'warning: PR head unavailable' \
    "stale-recorded: fetch of refs/pull/<n>/head should succeed"
  out=$(run_review_diff "$case_dir" task-x1 --consumer pr-fixed) || fail 'could not review the remote head for consumers'
  assert_contains "$out" "$PR_SHA:feature.txt" 'consumer review must use the freshly fetched head'
  out=$(run_review_diff "$case_dir" task-x1 --consumer stale-local) || fail 'no-match consumer review must succeed'
  assert_contains "$out" 'no tracked references' 'consumer review searched the stale recorded head'
  # Pre-fix behavior preferred reachable recorded pr_head= and would show stale-local.
  [ "$stale_sha" != "$PR_SHA" ] || fail "stale-recorded: fixture did not diverge recorded vs PR head"
  pass "fm-review-diff prefers freshly fetched PR head over a stale recorded pr_head="
}

test_pr_meta_fetches_pull_head_without_recorded_sha() {
  local case_dir out
  case_dir=$(make_case pr-fetch)
  stale_and_pr_commits "$case_dir"
  git -C "$case_dir/wt" push -q origin "pr-head-tmp:refs/pull/9/head"
  write_task_meta "$case_dir" "pr=https://github.com/example/repo/pull/9"

  out=$(run_review_diff "$case_dir" task-x1 2> "$case_dir/stderr")

  assert_contains "$out" '+pr-fixed' "pr-fetch: diff should use fetched PR head"
  assert_not_contains "$out" 'stale-local' "pr-fetch: diff must not use the stale local branch"
  assert_not_contains "$(cat "$case_dir/stderr")" 'warning: PR head unavailable' \
    "pr-fetch: should not warn when fetch succeeds"
  pass "fm-review-diff fetches refs/pull/<n>/head when pr_head= is absent"
}

test_no_pr_meta_uses_local_branch() {
  local case_dir out
  case_dir=$(make_case no-pr-meta)
  stale_and_pr_commits "$case_dir"
  write_task_meta "$case_dir"

  out=$(run_review_diff "$case_dir" task-x1 2> "$case_dir/stderr")

  assert_contains "$out" '+stale-local' "no-pr-meta: diff should still use the local branch"
  assert_not_contains "$out" '+pr-fixed' "no-pr-meta: diff must not jump to the unpushed PR commit"
  assert_not_contains "$(cat "$case_dir/stderr")" 'warning: PR head unavailable' \
    "no-pr-meta: no warning without pr= in meta"
  pass "fm-review-diff without pr= keeps the worktree-branch diff"
}

test_unreachable_pr_head_falls_back_with_warning() {
  local case_dir out err
  case_dir=$(make_case fetch-fallback)
  stale_and_pr_commits "$case_dir"
  git -C "$case_dir/wt" remote remove origin
  write_task_meta "$case_dir" \
    "pr=https://github.com/example/repo/pull/9" \
    "pr_head=deadbeefdeadbeefdeadbeefdeadbeefdeadbeef"

  set +e
  out=$(run_review_diff "$case_dir" task-x1 2> "$case_dir/stderr")
  set -e
  err=$(cat "$case_dir/stderr")

  assert_contains "$err" 'warning: PR head unavailable; diff may lag the open PR' \
    "fetch-fallback: must warn when PR head cannot be resolved"
  assert_contains "$out" '+stale-local' "fetch-fallback: should fall back to the local branch diff"
  assert_not_contains "$out" '+pr-fixed' "fetch-fallback: must not invent a PR head diff offline"
  pass "fm-review-diff falls back to local branch with a warning when PR head is unreachable"
}

test_recorded_branch_beats_moved_worktree_head() {
  local case_dir out
  case_dir=$(make_case recorded-branch)
  # The task ships on its recorded custom-prefix branch; the worktree's HEAD
  # has since moved to an unrelated branch and the legacy fm/<id> branch is
  # gone, so only meta can anchor the diff to the shipped work.
  git -C "$case_dir/wt" checkout -q -b fix/task-x1
  printf 'recorded-ship\n' > "$case_dir/wt/feature.txt"
  git -C "$case_dir/wt" add feature.txt
  git -C "$case_dir/wt" commit -qm "recorded ship work"
  git -C "$case_dir/wt" checkout -q -b roam main
  git -C "$case_dir/wt" branch -q -D fm/task-x1
  write_task_meta "$case_dir" "branch=fix/task-x1"

  out=$(run_review_diff "$case_dir" task-x1 2> "$case_dir/stderr")

  assert_contains "$out" '+recorded-ship' \
    "recorded-branch: diff must use the meta-recorded ship branch, not the moved worktree HEAD"
  pass "fm-review-diff reviews the meta-recorded ship branch even when the worktree HEAD moved off it"
}

test_corrupt_recorded_branch_is_refused() {
  local case_dir out status
  case_dir=$(make_case corrupt-branch)
  stale_and_pr_commits "$case_dir"
  # A space can never be part of a branch name, so this record can only be a
  # hand-edited or corrupt one: refusing is the only outcome that cannot diff
  # the wrong content by falling back to the moved worktree HEAD.
  write_task_meta "$case_dir" "branch=fix task-x1"

  set +e
  out=$(run_review_diff "$case_dir" task-x1 2> "$case_dir/stderr")
  status=$?
  set -e

  [ "$status" -ne 0 ] || fail "corrupt-branch: a corrupt recorded ship branch was accepted and reviewed the worktree HEAD"
  assert_contains "$(cat "$case_dir/stderr")" "invalid recorded ship branch 'fix task-x1'" \
    "corrupt-branch: the refusal did not name the branch it refused"
  assert_not_contains "$out" '+stale-local' \
    "corrupt-branch: the corrupt branch silently fell back to the worktree HEAD diff"
  pass "fm-review-diff refuses a corrupt recorded ship branch instead of reviewing the wrong content"
}

test_recorded_base_branch_is_the_review_base() {
  local case_dir out
  case_dir=$(make_case base-branch)
  git -C "$case_dir/project" checkout -q -b feature/hub main
  printf 'hub only\n' > "$case_dir/project/hub.txt"
  git -C "$case_dir/project" add hub.txt
  git -C "$case_dir/project" commit -qm "hub branch commit"
  git -C "$case_dir/project" push -q origin feature/hub
  git -C "$case_dir/wt" reset -q --hard origin/feature/hub 2>/dev/null \
    || { git -C "$case_dir/wt" fetch -q origin feature/hub && git -C "$case_dir/wt" reset -q --hard FETCH_HEAD; }
  printf 'task change\n' > "$case_dir/wt/feature.txt"
  git -C "$case_dir/wt" commit -qam "task change on hub"
  write_task_meta "$case_dir" "base_branch=feature/hub"

  out=$(run_review_diff "$case_dir" task-x1)
  assert_contains "$out" '+task change' "base-branch: the task's own change is missing from the review diff"
  assert_not_contains "$out" 'hub.txt' "base-branch: the base branch's own commit was reviewed as a task change"
  pass "fm-review-diff compares a task against its recorded base branch"
}

test_forgejo_pr_url_fetches_pull_head() {
  local case_dir out
  case_dir=$(make_case forgejo-pull-head)
  stale_and_pr_commits "$case_dir"
  git -C "$case_dir/wt" push -q origin "pr-head-tmp:refs/pull/12/head"
  write_task_meta "$case_dir" \
    "pr=https://codeberg.org/example/repo/pulls/12"

  out=$(run_review_diff "$case_dir" task-x1 2> "$case_dir/stderr")

  assert_contains "$out" '+pr-fixed' "forgejo-pull-head: diff should show the fetched Forgejo PR head content"
  assert_not_contains "$out" 'stale-local' "forgejo-pull-head: diff must not use the stale local branch"
  assert_not_contains "$(cat "$case_dir/stderr")" 'warning: PR head unavailable' \
    "forgejo-pull-head: should not warn when the Forgejo pull head is fetchable"
  pass "fm-review-diff fetches refs/pull/<n>/head for a Forgejo /pulls/<n> pr= URL"
}

test_forgejo_repo_named_pulls_resolves_by_last_segment() {
  local case_dir out
  case_dir=$(make_case forgejo-repo-named-pulls)
  stale_and_pr_commits "$case_dir"
  git -C "$case_dir/wt" push -q origin "pr-head-tmp:refs/pull/7/head"
  write_task_meta "$case_dir" \
    "pr=https://codeberg.org/example/pulls/pulls/7"

  out=$(run_review_diff "$case_dir" task-x1 2> "$case_dir/stderr")

  assert_contains "$out" '+pr-fixed' "forgejo-repo-named-pulls: the greedy /pulls/ split must resolve number 7"
  assert_not_contains "$out" 'stale-local' "forgejo-repo-named-pulls: diff must not use the stale local branch"
  pass "fm-review-diff resolves a Forgejo repo literally named pulls by the last /pulls/ segment"
}

test_forgejo_pr_url_falls_back_to_recorded_head() {
  local case_dir out
  case_dir=$(make_case forgejo-recorded-head)
  stale_and_pr_commits "$case_dir"
  # No remote pull ref: a recorded pr_head is the offline fallback.
  write_task_meta "$case_dir" \
    "pr=https://codeberg.org/example/repo/pulls/9" \
    "pr_head=$PR_SHA"

  out=$(run_review_diff "$case_dir" task-x1 2> "$case_dir/stderr")

  assert_contains "$out" '+pr-fixed' "forgejo-recorded-head: recorded pr_head must be the offline fallback"
  assert_not_contains "$out" 'stale-local' "forgejo-recorded-head: diff must not use the stale local branch"
  assert_not_contains "$(cat "$case_dir/stderr")" 'warning: PR head unavailable' \
    "forgejo-recorded-head: should not warn when recorded pr_head is reachable offline"
  pass "fm-review-diff falls back to a recorded Forgejo pr_head when the pull ref cannot be fetched"
}

test_interface_migration_consumers() {
  local case_dir project wt old_path compatible_path command out diff
  case_dir=$(make_case interface-migration)
  project="$case_dir/project"
  wt="$case_dir/wt"
  old_path='legacy/settings[mode].txt'
  compatible_path='config/default-mode'

  mkdir -p "$project"/{bin,config,legacy,templates}
  printf 'old\n' > "$project/$old_path"
  printf 'compatible\n' > "$project/$compatible_path"
  cat > "$project/bin/read-setting" <<'EOF'
cat "$1"
EOF
  command="bash bin/read-setting '$old_path'"
  printf '%s\n' "$command" > "$project/AGENTS.md"
  printf '%s\n' "$command" > "$project/bin/client"
  printf '%s\n' "$command" > "$project/templates/client.in"
  printf 'bash bin/read-setting %s\n' "$compatible_path" > "$project/bin/legacy-client"
  git -C "$project" add .
  git -C "$project" commit -qm 'install provider and consumers on local main'
  git -C "$wt" reset -q --hard main
  write_task_meta "$case_dir" mode=local-only

  assert_equals 'old' "$( (cd "$wt" && bash bin/client) )" 'pre-upgrade consumer works'
  git -C "$wt" rm -q -- "$old_path"
  mkdir -p "$wt/settings"
  printf 'updated\n' > "$wt/settings/current-mode"
  cat > "$wt/bin/read-setting" <<'EOF'
cat "${1:-settings/current-mode}"
EOF
  git -C "$wt" add .
  git -C "$wt" commit -qm 'switch provider to new default and remove old data path'
  if (cd "$wt" && bash bin/client) > /dev/null 2>&1; then
    fail 'obsolete consumer unexpectedly worked after upgrading'
  fi

  out=$(run_review_diff "$case_dir" task-x1 --consumer "$old_path") || fail 'could not review obsolete references'
  assert_contains "$out" ':AGENTS.md' 'review misses unchanged agent instructions'
  assert_contains "$out" ':bin/client' 'review misses the unchanged script'
  assert_contains "$out" ':templates/client.in' 'review misses the generator input'
  assert_not_contains "$out" "$old_path" 'consumer review should print paths without matching text'
  diff=$(run_review_diff "$case_dir" task-x1) || fail 'could not review provider change'
  assert_not_contains "$diff" 'AGENTS.md' 'local-only diff must use local main, where AGENTS.md already exists'
  assert_not_contains "$diff" 'bin/client' 'the client was unchanged in the broken delivery'

  printf 'bash bin/read-setting\n' > "$wt/AGENTS.md"
  cp "$wt/AGENTS.md" "$wt/bin/client"
  cp "$wt/AGENTS.md" "$wt/templates/client.in"
  git -C "$wt" commit -qam 'repair the instructions, script and generator input'
  # Review the delivery, even if the worktree has since acquired a stale edit.
  printf '%s\n' "$command" > "$wt/AGENTS.md"
  out=$(run_review_diff "$case_dir" task-x1 --consumer "$old_path") || fail 'no-match consumer review must succeed'
  assert_contains "$out" 'no tracked references' 'fixed delivery should have no obsolete references'
  assert_not_contains "$out" ':AGENTS.md' 'consumer review should ignore uncommitted files'
  git -C "$wt" checkout -q -- AGENTS.md
  out=$(run_review_diff "$case_dir" task-x1 --consumer "$compatible_path") || fail 'could not review compatible references'
  assert_contains "$out" ':bin/legacy-client' 'review must surface the compatible reference for assessment'
  assert_equals $'updated\nupdated\nupdated' "$( (cd "$wt" && bash AGENTS.md && bash bin/client && bash templates/client.in) )" \
    'each repaired consumer follows the new path'
  assert_equals 'compatible' "$( (cd "$wt" && bash bin/legacy-client) )" 'the supported old path still works'
  pass 'review finds unchanged instructions, scripts and templates and verifies repaired and compatible consumers'
}

test_interface_migration_consumers
test_pr_meta_uses_pr_head_not_stale_local
test_pr_meta_fetches_pull_head_without_recorded_sha
test_stale_recorded_pr_head_loses_to_fetched_pull_head
test_no_pr_meta_uses_local_branch
test_unreachable_pr_head_falls_back_with_warning
test_recorded_branch_beats_moved_worktree_head
test_corrupt_recorded_branch_is_refused
test_recorded_base_branch_is_the_review_base
test_forgejo_pr_url_fetches_pull_head
test_forgejo_repo_named_pulls_resolves_by_last_segment
test_forgejo_pr_url_falls_back_to_recorded_head
