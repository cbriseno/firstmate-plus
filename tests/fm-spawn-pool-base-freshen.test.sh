#!/usr/bin/env bash
# Regression tests for fm-spawn's pooled-worktree base refresh.
#
# A treehouse pool can return a clean detached worktree whose origin/main was
# advanced after the worktree was allocated.
# These tests drive the real spawn path with a fake terminal, then prove it
# starts the worker from the fetched origin tip, launches a clean origin-less
# pool as-is, or stops when a configured origin is unusable.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-spawn-pool-base-freshen)

configure_fixture_identity() {  # <project>
  git -C "$1" config user.name 'Firstmate Tests'
  git -C "$1" config user.email 'tests@example.invalid'
}

make_case() {
  local name=$1 id=$2 default=${3:-main} case_dir home project origin pool publisher fakebin initial
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  project="$case_dir/project"
  origin="$case_dir/origin.git"
  pool="$case_dir/pool"
  publisher="$case_dir/publisher"
  fakebin=$(make_spawn_fakebin "$case_dir/fake")

  mkdir -p "$home/data/$id" "$home/projects" "$home/state" "$home/config"
  printf 'codex\n' > "$home/config/crew-harness"
  fm_test_spawn_brief "$home" "$id"
  touch "$home/state/.last-watcher-beat"

  git init --quiet -b "$default" "$project"
  configure_fixture_identity "$project"
  printf 'base\n' > "$project/README.md"
  git -C "$project" add README.md
  git -C "$project" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm initial
  git clone --quiet --bare "$project" "$origin"
  git -C "$project" remote add origin "file://$origin"
  initial=$(git -C "$project" rev-parse HEAD)
  git -C "$project" worktree add --quiet --detach "$pool" "$initial"

  git clone --quiet "file://$origin" "$publisher"
  printf 'must survive a newly spawned branch\n' > "$publisher/advanced-main.txt"
  git -C "$publisher" add advanced-main.txt
  git -C "$publisher" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm advance-main
  git -C "$publisher" push --quiet origin "$default"

  printf '%s\n' "$case_dir|$home|$project|$pool|$fakebin|$initial|$default"
}

read_case_record() {
  IFS='|' read -r CASE_DIR HOME_DIR PROJECT_DIR POOL_DIR FAKEBIN_DIR INITIAL_SHA DEFAULT_BRANCH <<EOF
$1
EOF
}

run_spawn() {
  local id=$1
  shift
  fm_test_run_spawn "$HOME_DIR" "$POOL_DIR" "$FAKEBIN_DIR" \
    "$id" "$PROJECT_DIR" --model codex-test --effort high "$@"
}

test_remote_seeded_home_spawns_from_treehouse_pool() {
  local rec id out status lock
  id='pool-remote-seeded-r13'
  rec=$(make_case remote-seeded "$id")
  read_case_record "$rec"
  cat > "$HOME_DIR/.fm-secondmate-parent" <<'REC'
schema=fm-secondmate-parent.v1
route=remote
parent_host=parent-machine
REC

  out=$(run_spawn "$id" --scout)
  status=$?
  expect_code 0 "$status" \
    "a remote-seeded secondmate home should allocate and launch from its Treehouse pool"$'\n'"$out"
  assert_contains "$out" "spawned $id" \
    "the remote-seeded spawn did not report success"
  assert_grep "worktree=$POOL_DIR" "$HOME_DIR/state/$id.meta" \
    "the remote-seeded spawn did not publish its allocated pool worktree"
  lock=$(FM_HOME="$HOME_DIR" bash -c '. "$1"; fm_treehouse_project_lock_path "$2"' _ \
    "$ROOT/bin/fm-wake-lib.sh" "$PROJECT_DIR") \
    || fail "the launched remote-seeded home could not resolve its Treehouse project lock"
  case "$lock" in
    "$HOME_DIR/state/"*) ;;
    *) fail "the remote-seeded spawn anchored its lock outside its local root: $lock" ;;
  esac
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf '# remote-seeded Treehouse spawn command\n'
    printf '$ FM_HOME=%s bin/fm-spawn.sh %s %s --scout\n%s\nexit=%s\n' \
      "$HOME_DIR" "$id" "$PROJECT_DIR" "$out" "$status"
    printf 'published worktree=%s\nresolved project lock=%s\n' "$POOL_DIR" "$lock"
  fi
  pass "a remote-seeded secondmate home allocates and launches from its Treehouse pool"
}

test_linked_spawning_home_rejects_primary_before_refresh() {
  local rec id out status returned primary spawning before_reflog
  for returned in primary primary-alias spawning scout; do
    id="pool-linked-${returned}-r12"
    rec=$(make_case "linked-$returned" "$id")
    read_case_record "$rec"
    primary=$PROJECT_DIR
    spawning="$CASE_DIR/secondmate"
    git -C "$primary" worktree add --quiet --detach "$spawning" HEAD
    PROJECT_DIR=$spawning
    case "$returned" in
      primary) POOL_DIR=$primary ;;
      primary-alias)
        ln -s "$primary" "$CASE_DIR/primary-alias"
        POOL_DIR="$CASE_DIR/primary-alias"
        ;;
      spawning) POOL_DIR=$spawning ;;
    esac
    before_reflog=$(git -C "$primary" reflog)
    # The assertion concerns identity, not how long an unchanged cwd is polled.
    fm_test_fake_sleep_noop "$FAKEBIN_DIR"

    out=$(run_spawn "$id" --scout)
    status=$?
    if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
      printf '# evidence begin: linked-home spawn, returned=%s\n' "$returned"
      printf '$ bin/fm-spawn.sh %s %s --scout\n%s\nexit=%s\n' "$id" "$PROJECT_DIR" "$out" "$status"
      printf 'primary HEAD before=%s after=%s\n' "$INITIAL_SHA" "$(git -C "$primary" rev-parse HEAD)"
      printf 'primary reflog before:\n%s\nprimary reflog after:\n%s\n' "$before_reflog" "$(git -C "$primary" reflog)"
      if [ -e "$primary/.git/FETCH_HEAD" ]; then
        printf 'FETCH_HEAD:\n'; cat "$primary/.git/FETCH_HEAD"
      else
        printf 'FETCH_HEAD absent\n'
      fi
      if [ -e "$HOME_DIR/state/$id.meta" ]; then
        printf 'saved task metadata:\n'; cat "$HOME_DIR/state/$id.meta"
        printf 'worker HEAD=%s origin/main=%s\n' "$(git -C "$POOL_DIR" rev-parse HEAD)" "$(git -C "$POOL_DIR" rev-parse origin/main)"
      else
        printf 'task metadata absent\n'
      fi
      printf '# evidence end\n'
    fi
    if [ "$returned" = scout ]; then
      expect_code 0 "$status" "a genuine scout copy from a linked home should launch"$'\n'"$out"
      assert_grep "worktree=$POOL_DIR" "$HOME_DIR/state/$id.meta" \
        "spawn did not record the genuine scout copy"
      [ "$(git -C "$POOL_DIR" rev-parse HEAD)" = "$(git -C "$POOL_DIR" rev-parse origin/main)" ] \
        || fail "spawn did not refresh the genuine scout copy"
    else
      [ "$status" -ne 0 ] || fail "linked spawning home accepted $returned as a disposable copy"
      # None of these is an isolated copy, so the worktree poll never adopts one
      # and the wait runs out instead: the spawning directory fails the poll's
      # own project comparison, and the repository primary (named directly or
      # through a symlink) fails the isolation screen the poll shares with the
      # guard. The refusal names the last path the pane reported.
      assert_contains "$out" "did not enter an isolated worktree" \
        "spawn did not explain its isolation refusal"
      assert_contains "$out" "last seen" "refusal did not name the path the pane reported"
      [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "refused spawn published task metadata"
      [ ! -e "$primary/.git/FETCH_HEAD" ] || fail "refused spawn fetched before proving isolation"
    fi
    [ "$(git -C "$primary" rev-parse HEAD)" = "$INITIAL_SHA" ] \
      || fail "spawn reset the repository primary from a linked home"
    [ "$(git -C "$primary" reflog)" = "$before_reflog" ] \
      || fail "spawn touched the primary reflog from a linked home"
    pass "linked spawning home: $returned preserves the primary before any refresh"
  done
}

test_stale_pool_base_refreshes_before_branching() {
  local rec id out status current branch_head
  id='pool-current-base-r1'
  rec=$(make_case current-base "$id")
  read_case_record "$rec"

  out=$(run_spawn "$id" --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "spawn should refresh a stale pooled worktree"
  assert_contains "$out" "spawned $id" "spawn did not report success"
  current=$(git -C "$POOL_DIR" rev-parse origin/main)
  branch_head=$(git -C "$POOL_DIR" rev-parse HEAD)
  [ "$branch_head" = "$current" ] || fail "spawn left the pooled worktree on stale history"
  [ "$branch_head" != "$INITIAL_SHA" ] || fail "fixture did not prove origin/main advanced past the pool base"
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf '# observed spawn: %s\n' "$(printf '%s\n' "$out" | tail -n 1)"
    printf '# observed base: HEAD=%s origin/main=%s advanced-main=%s\n' \
      "$branch_head" "$current" "$(cat "$POOL_DIR/advanced-main.txt")"
  fi

  id='pool-current-base-repeat-r1'
  fm_test_spawn_brief "$HOME_DIR" "$id"
  out=$(run_spawn "$id" --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "repeating the base refresh should be idempotent"
  [ "$(git -C "$POOL_DIR" rev-parse HEAD)" = "$current" ] \
    || fail "an idempotent repeat moved the pool away from current origin/main"

  git -C "$POOL_DIR" checkout --quiet -b "fm/$id"
  git -C "$POOL_DIR" diff --exit-code origin/main...HEAD >/dev/null \
    || fail "a branch created after spawn differs from current origin/main"
  assert_grep 'must survive a newly spawned branch' "$POOL_DIR/advanced-main.txt" \
    "the branch created after spawn omitted advanced-main content"
  pass "a stale pooled worktree refreshes to current origin/main before a crew branch is created"
}

test_non_main_default_branch_refreshes_before_branching() {
  local rec id out status current branch_head
  id='pool-current-trunk-r2'
  rec=$(make_case current-trunk "$id" trunk)
  read_case_record "$rec"

  out=$(run_spawn "$id" --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "spawn should refresh a stale pooled worktree on a non-main default branch"
  current=$(git -C "$POOL_DIR" rev-parse "origin/$DEFAULT_BRANCH")
  branch_head=$(git -C "$POOL_DIR" rev-parse HEAD)
  [ "$branch_head" = "$current" ] || fail "spawn did not refresh to current origin/$DEFAULT_BRANCH"
  [ "$branch_head" != "$INITIAL_SHA" ] || fail "fixture did not prove origin/$DEFAULT_BRANCH advanced past the pool base"
  pass "a stale pooled worktree resolves and refreshes a non-main default branch"
}

make_originless_case() {  # <name> <id>
  local name=$1 id=$2 case_dir home project pool fakebin initial
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  project="$case_dir/project"
  pool="$case_dir/pool"
  fakebin=$(make_spawn_fakebin "$case_dir/fake")

  mkdir -p "$home/data/$id" "$home/projects" "$home/state" "$home/config"
  printf 'codex\n' > "$home/config/crew-harness"
  fm_test_spawn_brief "$home" "$id"
  touch "$home/state/.last-watcher-beat"

  git init --quiet -b main "$project"
  configure_fixture_identity "$project"
  printf 'base\n' > "$project/README.md"
  git -C "$project" add README.md
  git -C "$project" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm initial
  initial=$(git -C "$project" rev-parse HEAD)
  git -C "$project" worktree add --quiet --detach "$pool" "$initial"

  printf '%s\n' "$case_dir|$home|$project|$pool|$fakebin|$initial|main"
}

test_originless_pool_launches_without_a_freshness_fetch() {
  local rec id out status before
  id='pool-originless-r6'
  rec=$(make_originless_case originless "$id")
  read_case_record "$rec"
  ! git -C "$POOL_DIR" remote get-url origin >/dev/null 2>&1 \
    || fail "fixture unexpectedly configured an origin remote"
  before=$(git -C "$POOL_DIR" rev-parse HEAD)

  out=$(run_spawn "$id" --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "spawn should launch a local-only pooled worktree with no origin"$'\n'"$out"
  assert_contains "$out" "spawned $id" "spawn did not report success for the origin-less pool"
  assert_not_contains "$out" "could not fetch origin" \
    "spawn attempted a freshness fetch against a nonexistent origin"
  [ ! -e "$POOL_DIR/.git/FETCH_HEAD" ] || fail "spawn fetched against a pooled worktree with no origin"
  [ "$(git -C "$POOL_DIR" rev-parse HEAD)" = "$before" ] \
    || fail "spawn moved HEAD on an origin-less pooled worktree that had nothing to refresh against"
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf '# observed origin-less launch: %s\n' "$(printf '%s\n' "$out" | tail -n 1)"
  fi
  pass "an origin-less pooled worktree launches as-is, skipping the freshness gate"
}

test_originless_dirty_pool_refuses_without_discarding_work() {
  local rec id out status before
  id='pool-originless-dirty-r1'
  rec=$(make_originless_case originless-dirty "$id")
  read_case_record "$rec"
  before=$(git -C "$POOL_DIR" rev-parse HEAD)
  printf 'keep this local work\n' > "$POOL_DIR/uncommitted.txt"

  out=$(run_spawn "$id" --mode no-mistakes --yolo off)
  status=$?
  [ "$status" -ne 0 ] || fail "spawn succeeded despite a dirty origin-less pooled worktree"
  assert_contains "$out" "is not clean" \
    "spawn did not clearly refuse a dirty origin-less pooled worktree"
  [ "$(git -C "$POOL_DIR" rev-parse HEAD)" = "$before" ] \
    || fail "spawn moved HEAD while refusing a dirty origin-less pooled worktree"
  assert_grep 'keep this local work' "$POOL_DIR/uncommitted.txt" \
    "spawn discarded local work from an origin-less pool"
  pass "a dirty origin-less pooled worktree is refused without discarding its local work"
}

test_origin_config_without_url_refuses_pool() {
  local rec id out status before
  id='pool-origin-without-url-r1'
  rec=$(make_originless_case origin-without-url "$id")
  read_case_record "$rec"
  git -C "$POOL_DIR" config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
  before=$(git -C "$POOL_DIR" rev-parse HEAD)

  out=$(run_spawn "$id" --mode no-mistakes --yolo off)
  status=$?
  [ "$status" -ne 0 ] || fail "spawn succeeded despite an origin configuration with no URL"
  assert_contains "$out" "could not fetch origin" \
    "spawn did not refuse an origin configuration with no URL as unusable"
  [ "$(git -C "$POOL_DIR" rev-parse HEAD)" = "$before" ] \
    || fail "spawn moved HEAD after finding an unusable origin configuration"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "refused spawn published task metadata"
  pass "an origin configuration without a URL refuses the pooled worktree"
}

test_empty_origin_config_section_refuses_pool() {
  local rec id out status before config
  id='pool-empty-origin-section-r1'
  rec=$(make_originless_case empty-origin-section "$id")
  read_case_record "$rec"
  config=$(git -C "$POOL_DIR" rev-parse --path-format=absolute --git-path config)
  printf '\n[remote "origin"]\n' >> "$config"
  before=$(git -C "$POOL_DIR" rev-parse HEAD)

  out=$(run_spawn "$id" --mode no-mistakes --yolo off)
  status=$?
  [ "$status" -ne 0 ] || fail "spawn succeeded despite an empty origin configuration section"
  assert_contains "$out" "could not fetch origin" \
    "spawn did not refuse an empty origin configuration section as unusable"
  [ "$(git -C "$POOL_DIR" rev-parse HEAD)" = "$before" ] \
    || fail "spawn moved HEAD after finding an empty origin configuration section"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "refused spawn published task metadata"
  pass "an empty origin configuration section refuses the pooled worktree"
}

test_empty_only_included_origin_config_section_launches_pool() {
  local rec id out status before config included
  id='pool-empty-only-included-origin-section-r1'
  rec=$(make_originless_case empty-only-included-origin-section "$id")
  read_case_record "$rec"
  config=$(git -C "$POOL_DIR" rev-parse --path-format=absolute --git-path config)
  included=$(dirname "$config")/empty-origin.inc
  printf '[remote "origin"]\n' > "$included"
  git -C "$POOL_DIR" config include.path "$(basename "$included")"
  before=$(git -C "$POOL_DIR" rev-parse HEAD)

  out=$(run_spawn "$id" --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "spawn should proceed when an included empty origin section is not enumerable"$'\n'"$out"
  assert_contains "$out" "spawned $id" "spawn did not report success for the undetectable included section"
  assert_not_contains "$out" "could not fetch origin" \
    "spawn treated an undetectable included empty section as a configured origin"
  [ "$(git -C "$POOL_DIR" rev-parse HEAD)" = "$before" ] \
    || fail "spawn moved HEAD despite treating the included empty section as origin-less"
  pass "an empty-only included origin section documents the accepted detection boundary"
}

test_inactive_conditional_origin_include_launches_pool() {
  local rec id out status before config included
  id='pool-inactive-origin-include-r1'
  rec=$(make_originless_case inactive-origin-include "$id")
  read_case_record "$rec"
  config=$(git -C "$POOL_DIR" rev-parse --path-format=absolute --git-path config)
  included=$(dirname "$config")/inactive-origin.inc
  printf '[fm-test]\n\tmarker = true\n[remote "origin"]\n' > "$included"
  git -C "$POOL_DIR" config 'includeIf.gitdir:/never/matches/this/worktree/.path' "$included"
  before=$(git -C "$POOL_DIR" rev-parse HEAD)

  out=$(run_spawn "$id" --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "spawn should ignore an inactive conditional origin include"$'\n'"$out"
  assert_contains "$out" "spawned $id" "spawn did not report success with an inactive origin include"
  [ "$(git -C "$POOL_DIR" rev-parse HEAD)" = "$before" ] \
    || fail "spawn moved HEAD despite having no effective origin"
  pass "an inactive conditional origin include leaves the pooled worktree origin-less"
}

test_unreachable_origin_refuses_stale_pool_base() {
  local rec id out status before after
  id='pool-unreachable-origin-r2'
  rec=$(make_case unreachable-origin "$id")
  read_case_record "$rec"
  git -C "$POOL_DIR" remote set-url origin "file://$CASE_DIR/missing-origin.git"
  before=$(git -C "$POOL_DIR" rev-parse HEAD)

  out=$(run_spawn "$id" --mode no-mistakes --yolo off)
  status=$?
  [ "$status" -ne 0 ] || fail "spawn succeeded despite an unreachable origin"
  assert_contains "$out" "could not fetch origin" \
    "spawn did not clearly refuse an unreachable origin"
  after=$(git -C "$POOL_DIR" rev-parse HEAD)
  [ "$after" = "$before" ] || fail "spawn changed the pooled worktree after origin became unreachable"
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf '# observed unreachable-origin refusal: %s\n' "$(printf '%s\n' "$out" | tail -n 1)"
  fi
  pass "an unreachable origin refuses a potentially stale pooled worktree"
}

test_direct_pr_and_scout_refresh_before_launch() {
  local rec id out status contract current
  for contract in direct-pr scout; do
    id="pool-${contract}-r3"
    rec=$(make_case "$contract" "$id")
    read_case_record "$rec"
    if [ "$contract" = scout ]; then
      out=$(run_spawn "$id" --scout)
    else
      out=$(run_spawn "$id" --mode direct-PR --yolo off)
    fi
    status=$?
    expect_code 0 "$status" "$contract spawn should refresh a stale pooled worktree"
    current=$(git -C "$POOL_DIR" rev-parse origin/main)
    [ "$(git -C "$POOL_DIR" rev-parse HEAD)" = "$current" ] \
      || fail "$contract spawn did not start at current origin/main"
    assert_grep 'must survive a newly spawned branch' "$POOL_DIR/advanced-main.txt" \
      "$contract spawn omitted advanced-main content"
    if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
      printf '# observed %s spawn: %s\n' "$contract" "$(printf '%s\n' "$out" | tail -n 1)"
    fi
  done
  pass "direct-PR ships and scouts both refresh stale pooled worktrees before launch"
}

test_local_only_starts_from_the_local_branch() {
  local rec id out status origin_tip landed upstream publisher
  id='pool-local-only-r14'
  rec=$(make_case local-landed "$id")
  read_case_record "$rec"
  publisher="$CASE_DIR/publisher"
  origin_tip=$(git -C "$PROJECT_DIR" ls-remote origin refs/heads/main | cut -f1)

  # Local branch behind the remote: it is still the base, with a warning.
  out=$(run_spawn "$id" --mode local-only --yolo off)
  status=$?
  expect_code 0 "$status" "a local-only spawn behind its remote should launch"$'\n'"$out"
  [ "$(git -C "$POOL_DIR" rev-parse HEAD)" = "$INITIAL_SHA" ] \
    || fail "a local-only spawn whose local branch is behind the remote did not start from the local branch"
  assert_contains "$out" "warning: local main ($INITIAL_SHA) does not contain origin/main ($origin_tip)" \
    "a local-only spawn behind its remote did not name both heads"
  assert_contains "$out" "upstream commits are not included until the operator syncs" \
    "a local-only spawn behind its remote did not say upstream commits are left out"

  # A local landing (bin/fm-merge-local.sh) leaves the local branch ahead.
  git -C "$PROJECT_DIR" merge --quiet --ff-only "$origin_tip"
  printf 'landed locally\n' > "$PROJECT_DIR/landed.txt"
  git -C "$PROJECT_DIR" add landed.txt
  git -C "$PROJECT_DIR" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm landed
  landed=$(git -C "$PROJECT_DIR" rev-parse main)

  id='pool-local-only-pr-r14'
  fm_test_spawn_brief "$HOME_DIR" "$id"
  out=$(run_spawn "$id" --mode direct-PR --yolo off)
  status=$?
  expect_code 0 "$status" "a direct-PR spawn should launch"$'\n'"$out"
  [ "$(git -C "$POOL_DIR" rev-parse HEAD)" = "$origin_tip" ] \
    || fail "a direct-PR spawn started from unpublished local commits instead of the remote tip"

  id='pool-local-only-ship-r14'
  fm_test_spawn_brief "$HOME_DIR" "$id"
  out=$(run_spawn "$id" --mode local-only --yolo off)
  status=$?
  expect_code 0 "$status" "a local-only ship after a local landing should launch"$'\n'"$out"
  [ "$(git -C "$POOL_DIR" rev-parse HEAD)" = "$landed" ] \
    || fail "a local-only ship started from the remote tip and lost the locally landed commit"
  assert_not_contains "$out" "does not contain origin/main" \
    "a local-only ship whose local branch contains the remote tip warned anyway"

  printf -- '- %s [local-only] - fixture (added 2026-10-27)\n' "$(basename "$PROJECT_DIR")" > "$HOME_DIR/data/projects.md"
  id='pool-local-only-scout-r14'
  fm_test_spawn_brief "$HOME_DIR" "$id"
  git -C "$POOL_DIR" checkout --quiet --detach "$origin_tip"
  out=$(run_spawn "$id" --scout)
  status=$?
  expect_code 0 "$status" "a scout of a local-only project should launch"$'\n'"$out"
  [ "$(git -C "$POOL_DIR" rev-parse HEAD)" = "$landed" ] \
    || fail "a scout of a local-only project read the remote tip instead of the landed local branch"
  assert_present "$POOL_DIR/landed.txt" "the local-only scout copy is missing the landed file"

  # Upstream moves after the local landing: the two heads have diverged.
  printf 'upstream moved\n' > "$publisher/upstream.txt"
  git -C "$publisher" add upstream.txt
  git -C "$publisher" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm upstream
  git -C "$publisher" push --quiet origin main
  upstream=$(git -C "$publisher" rev-parse HEAD)

  id='pool-local-only-diverged-ship-r14'
  fm_test_spawn_brief "$HOME_DIR" "$id"
  out=$(run_spawn "$id" --mode local-only --yolo off)
  status=$?
  expect_code 0 "$status" "a local-only ship whose local branch diverged from the remote should launch"$'\n'"$out"
  [ "$(git -C "$POOL_DIR" rev-parse HEAD)" = "$landed" ] \
    || fail "a diverged local-only ship started from the remote tip and lost the locally landed commit"
  assert_contains "$out" "warning: local main ($landed) does not contain origin/main ($upstream)" \
    "a diverged local-only ship did not name both heads"
  assert_contains "$out" "upstream commits are not included until the operator syncs" \
    "a diverged local-only ship did not say upstream commits are left out"
  assert_absent "$POOL_DIR/upstream.txt" "a diverged local-only ship included the unsynced upstream commit"

  id='pool-local-only-diverged-scout-r14'
  fm_test_spawn_brief "$HOME_DIR" "$id"
  git -C "$POOL_DIR" checkout --quiet --detach "$upstream"
  out=$(run_spawn "$id" --scout)
  status=$?
  expect_code 0 "$status" "a scout of a diverged local-only project should launch"$'\n'"$out"
  [ "$(git -C "$POOL_DIR" rev-parse HEAD)" = "$landed" ] \
    || fail "a scout of a diverged local-only project read the remote tip instead of the landed local branch"
  assert_contains "$out" "warning: local main ($landed) does not contain origin/main ($upstream)" \
    "a scout of a diverged local-only project did not name both heads"
  pass "local-only ships and scouts start from the local branch, warning when it lacks the remote tip; other modes keep the remote tip"
}

test_dirty_pool_refuses_without_discarding_work() {
  local rec id out status before
  id='pool-dirty-refusal-r4'
  rec=$(make_case dirty-refusal "$id")
  read_case_record "$rec"
  before=$(git -C "$POOL_DIR" rev-parse HEAD)
  printf 'keep this local work\n' > "$POOL_DIR/uncommitted.txt"

  out=$(run_spawn "$id" --mode no-mistakes --yolo off)
  status=$?
  [ "$status" -ne 0 ] || fail "spawn succeeded despite a dirty pooled worktree"
  assert_contains "$out" "is not clean" "spawn did not clearly refuse a dirty pooled worktree"
  [ "$(git -C "$POOL_DIR" rev-parse HEAD)" = "$before" ] \
    || fail "spawn moved HEAD while refusing a dirty pooled worktree"
  assert_grep 'keep this local work' "$POOL_DIR/uncommitted.txt" \
    "spawn discarded uncommitted work while refusing the pool"
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf '# observed dirty refusal: %s; preserved=%s\n' \
      "$(printf '%s\n' "$out" | tail -n 1)" "$(cat "$POOL_DIR/uncommitted.txt")"
  fi
  pass "a dirty pooled worktree is refused without discarding its local work"
}

test_unresolved_remote_default_refuses_pool() {
  local rec id out status before
  id='pool-unresolved-default-r5'
  rec=$(make_case unresolved-default "$id")
  read_case_record "$rec"
  git --git-dir="$CASE_DIR/origin.git" symbolic-ref HEAD refs/heads/missing-default
  before=$(git -C "$POOL_DIR" rev-parse HEAD)

  out=$(run_spawn "$id" --mode no-mistakes --yolo off)
  status=$?
  [ "$status" -ne 0 ] || fail "spawn succeeded despite an unresolved remote default branch"
  assert_contains "$out" "could not resolve origin's current default branch" \
    "spawn did not clearly refuse an unresolved remote default branch"
  [ "$(git -C "$POOL_DIR" rev-parse HEAD)" = "$before" ] \
    || fail "spawn moved HEAD after failing to resolve the remote default branch"
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf '# observed unresolved-default refusal: %s\n' "$(printf '%s\n' "$out" | tail -n 1)"
  fi
  pass "an unresolved remote default branch refuses the pooled worktree"
}

# A slot left on a stale submodule pin is the field failure this diagnosis exists
# for: a refresh moved the superproject and left the submodule behind, so the
# refusal fires a spawn later, on a slot whose own `git status` looks clean to the
# operator. Nothing here is converged - the gate only has to say why. The fixture
# only builds the repositories; the residue itself is produced by a real spawn, so
# these tests cover the reset that actually strands the submodule.
make_submodule_case() {  # <name> <id>
  local name=$1 id=$2 case_dir home project origin pool publisher fakebin sub subpin1 subpin2 advanced
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  project="$case_dir/project"
  origin="$case_dir/origin.git"
  pool="$case_dir/pool"
  publisher="$case_dir/publisher"
  sub="$case_dir/sub-origin"
  fakebin=$(make_spawn_fakebin "$case_dir/fake")

  mkdir -p "$home/data/$id" "$home/projects" "$home/state" "$home/config"
  printf 'codex\n' > "$home/config/crew-harness"
  fm_test_spawn_brief "$home" "$id"
  touch "$home/state/.last-watcher-beat"

  git init --quiet -b main "$sub"
  printf 'pin one\n' > "$sub/lib.txt"
  git -C "$sub" add lib.txt
  git -C "$sub" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm sub-one
  subpin1=$(git -C "$sub" rev-parse HEAD)
  printf 'pin two\n' > "$sub/lib.txt"
  git -C "$sub" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qam sub-two
  subpin2=$(git -C "$sub" rev-parse HEAD)
  git -C "$sub" checkout --quiet "$subpin1"

  git init --quiet -b main "$project"
  configure_fixture_identity "$project"
  printf 'base\n' > "$project/README.md"
  git -C "$project" add README.md
  git -C "$project" -c protocol.file.allow=always -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' \
    submodule --quiet add "file://$sub" ui
  git -C "$project" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm initial
  git clone --quiet --bare "$project" "$origin"
  git -C "$project" remote add origin "file://$origin"
  git -C "$project" worktree add --quiet --detach "$pool" HEAD
  git -C "$pool" -c protocol.file.allow=always submodule --quiet update --init

  # Advance origin and move the submodule pin, exactly as the field incident did.
  git clone --quiet "file://$origin" "$publisher"
  git -C "$publisher" -c protocol.file.allow=always submodule --quiet update --init
  git -C "$publisher/ui" checkout --quiet "$subpin2"
  git -C "$publisher" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qam advance-pin
  git -C "$publisher" push --quiet origin main
  advanced=$(git -C "$publisher" rev-parse HEAD)

  printf '%s\n' "$case_dir|$home|$project|$pool|$fakebin|$subpin1|$subpin2|$advanced"
}

read_submodule_case() {
  IFS='|' read -r CASE_DIR HOME_DIR PROJECT_DIR POOL_DIR FAKEBIN_DIR SUBPIN1 SUBPIN2 ADVANCED_SHA <<EOF
$1
EOF
}

# The first of two consecutive spawns: it succeeds, resets the superproject onto
# the base that moved the pin, and leaves the submodule checkout on the pin the
# old base recorded. That reset is what strands the slot, so every case below
# starts from residue this code path actually produced rather than a hand-built one.
strand_submodule_pin_via_spawn() {  # <seed-id>
  local id=$1 out status
  fm_test_spawn_brief "$HOME_DIR" "$id"
  out=$(run_spawn "$id" --mode no-mistakes --yolo off)
  status=$?
  expect_code 0 "$status" "the spawn that moves the submodule pin should succeed: $out"
  assert_contains "$out" "spawned $id" "the spawn that moves the submodule pin did not report success"
  [ "$(git -C "$POOL_DIR" rev-parse HEAD)" = "$ADVANCED_SHA" ] \
    || fail "the first spawn did not move the pooled base across the moved submodule pin"
  [ "$(git -C "$POOL_DIR/ui" rev-parse HEAD)" = "$SUBPIN1" ] \
    || fail "the first spawn did not strand the submodule on the pin the old base recorded"
}

test_stale_submodule_pin_explains_itself() {
  local rec id out status before before_sub
  id='pool-stale-pin-r7'
  rec=$(make_submodule_case stale-pin "$id")
  read_submodule_case "$rec"
  strand_submodule_pin_via_spawn 'pool-stale-pin-seed-r7'
  git -C "$POOL_DIR" remote remove origin
  before=$(git -C "$POOL_DIR" rev-parse HEAD)
  before_sub=$(git -C "$POOL_DIR/ui" rev-parse HEAD)

  out=$(run_spawn "$id" --mode no-mistakes --yolo off)
  status=$?
  [ "$status" -ne 0 ] || fail "the second spawn launched from a slot carrying a stale submodule pin"
  assert_contains "$out" "stale submodule checkout" \
    "refusal did not name the cause as a stale submodule checkout"
  assert_contains "$out" "submodule 'ui'" "refusal did not name the submodule"
  assert_contains "$out" "$SUBPIN1" "refusal did not report the pin the slot actually has"
  assert_contains "$out" "$SUBPIN2" "refusal did not report the pin the base records"
  # No remedy is printed on purpose: the containment check reads local refs only,
  # so a stale remote-tracking ref can make an unpushed commit look contained, and
  # a checkout command on that judgement could cost the operator a commit.
  assert_not_contains "$out" "submodule update --checkout" \
    "refusal printed a remedy command the containment check cannot stand behind"
  assert_not_contains "$out" "refusing to discard uncommitted work" \
    "a stale pin was misreported as uncommitted work"
  [ "$(git -C "$POOL_DIR" rev-parse HEAD)" = "$before" ] \
    || fail "spawn moved HEAD while refusing a stale submodule pin"
  [ "$(git -C "$POOL_DIR/ui" rev-parse HEAD)" = "$before_sub" ] \
    || fail "spawn converged the submodule; this gate must never touch the slot"
  if [ "${FM_TEST_EVIDENCE:-0}" = 1 ]; then
    printf '# observed stale-pin refusal: %s\n' "$(printf '%s\n' "$out" | grep 'submodule' | head -n 1)"
  fi
  pass "an origin-less pool with a stale submodule pin refuses while naming both pins and no remedy"
}

test_unpushed_submodule_commit_is_still_uncommitted_work() {
  local rec id out status unpushed before before_sub
  id='pool-sub-unpushed-r10'
  rec=$(make_submodule_case sub-unpushed "$id")
  read_submodule_case "$rec"
  strand_submodule_pin_via_spawn 'pool-sub-unpushed-seed-r10'
  # A commit made inside the submodule and never pushed leaves the submodule work
  # tree clean and the pins different - the same two facts a stale pin shows. Any
  # checkout of the recorded pin would move HEAD off this commit and leave it
  # unreferenced, so this case must keep the conservative refusal.
  printf 'unlanded submodule work\n' > "$POOL_DIR/ui/unlanded.txt"
  git -C "$POOL_DIR/ui" add unlanded.txt
  git -C "$POOL_DIR/ui" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' \
    commit -qm unlanded-submodule-work
  unpushed=$(git -C "$POOL_DIR/ui" rev-parse HEAD)
  [ -z "$(git -C "$POOL_DIR/ui" status --porcelain)" ] \
    || fail "fixture did not leave the submodule work tree clean"
  [ "$unpushed" != "$(git -C "$POOL_DIR" rev-parse "HEAD:ui")" ] \
    || fail "fixture did not leave the recorded pin different from what is checked out"
  before=$(git -C "$POOL_DIR" rev-parse HEAD)
  before_sub=$unpushed

  out=$(run_spawn "$id" --mode no-mistakes --yolo off)
  status=$?
  [ "$status" -ne 0 ] || fail "spawn launched from a slot holding an unpushed submodule commit"
  assert_contains "$out" "refusing to discard uncommitted work" \
    "an unpushed submodule commit was not refused as uncommitted work"
  assert_not_contains "$out" "stale submodule checkout" \
    "an unpushed submodule commit was misreported as a stale pin"
  assert_not_contains "$out" "is checked out at" \
    "an unpushed submodule commit still drew the stale-pin diagnosis"
  [ "$(git -C "$POOL_DIR/ui" rev-parse HEAD)" = "$before_sub" ] \
    || fail "spawn moved the submodule off its unpushed commit"
  git -C "$POOL_DIR/ui" cat-file -e "$unpushed^{commit}" \
    || fail "the unpushed submodule commit did not survive the refusal"
  assert_grep 'unlanded submodule work' "$POOL_DIR/ui/unlanded.txt" \
    "spawn discarded the unpushed submodule work while refusing the pool"
  [ "$(git -C "$POOL_DIR" rev-parse HEAD)" = "$before" ] \
    || fail "spawn moved HEAD while refusing a slot holding an unpushed submodule commit"
  pass "an unpushed submodule commit keeps the uncommitted-work refusal and survives it"
}

test_work_inside_submodule_is_still_uncommitted_work() {
  local rec id out status
  id='pool-sub-work-r8'
  rec=$(make_submodule_case sub-work "$id")
  read_submodule_case "$rec"
  strand_submodule_pin_via_spawn 'pool-sub-work-seed-r8'
  # Put the submodule back on the pin the base records, so the ONLY deviation is
  # real work inside it. This must never be softened into a stale-pin diagnosis.
  git -C "$POOL_DIR/ui" checkout --quiet "$SUBPIN2"
  printf 'work that must survive\n' > "$POOL_DIR/ui/keep-me.txt"

  out=$(run_spawn "$id" --mode no-mistakes --yolo off)
  status=$?
  [ "$status" -ne 0 ] || fail "spawn launched from a slot holding work inside a submodule"
  assert_contains "$out" "refusing to discard uncommitted work" \
    "work inside a submodule was not refused as uncommitted work"
  assert_not_contains "$out" "stale submodule checkout" \
    "real work inside a submodule was misreported as a stale pin"
  assert_grep 'work that must survive' "$POOL_DIR/ui/keep-me.txt" \
    "spawn discarded work inside the submodule while refusing the pool"
  pass "work inside a submodule is still refused as uncommitted work, not called stale"
}

test_stale_pin_carrying_real_work_is_not_called_stale() {
  local rec id out status
  id='pool-sub-both-r9'
  rec=$(make_submodule_case sub-both "$id")
  read_submodule_case "$rec"
  strand_submodule_pin_via_spawn 'pool-sub-both-seed-r9'
  # Stale pin AND real work inside it: calling this merely stale would be wrong, so
  # the refusal must stay the conservative one.
  printf 'work that must survive\n' > "$POOL_DIR/ui/keep-me.txt"

  out=$(run_spawn "$id" --mode no-mistakes --yolo off)
  status=$?
  [ "$status" -ne 0 ] || fail "spawn launched from a slot with a stale pin and work inside it"
  assert_contains "$out" "refusing to discard uncommitted work" \
    "a stale pin carrying real work was not refused as uncommitted work"
  assert_not_contains "$out" "stale submodule checkout" \
    "a submodule holding real work was reported as merely stale"
  assert_grep 'work that must survive' "$POOL_DIR/ui/keep-me.txt" \
    "spawn discarded work inside the submodule while refusing the pool"
  pass "a stale pin carrying real work is refused conservatively, never called stale"
}

test_stale_pin_beside_other_dirt_reports_one_verdict() {
  local rec id out status
  id='pool-sub-mixed-r11'
  rec=$(make_submodule_case sub-mixed "$id")
  read_submodule_case "$rec"
  strand_submodule_pin_via_spawn 'pool-sub-mixed-seed-r11'
  # Git sorts status paths, so the stale 'ui' entry is scanned before this file.
  # The conservative verdict must not arrive contradicted by a stale-pin line.
  printf 'notes the operator still wants\n' > "$POOL_DIR/zz-notes.txt"

  out=$(run_spawn "$id" --mode no-mistakes --yolo off)
  status=$?
  [ "$status" -ne 0 ] || fail "spawn launched from a slot with a stale pin beside an untracked file"
  assert_contains "$out" "refusing to discard uncommitted work" \
    "a stale pin beside an untracked file was not refused as uncommitted work"
  assert_not_contains "$out" "stale submodule checkout" \
    "a slot carrying more than a stale pin was reported as merely stale"
  assert_not_contains "$out" "is checked out at" \
    "the stale-pin diagnosis was printed alongside the conservative refusal"
  assert_grep 'notes the operator still wants' "$POOL_DIR/zz-notes.txt" \
    "spawn discarded the untracked file while refusing the pool"
  pass "a stale pin beside other dirt yields the conservative refusal alone, with no stale-pin line"
}

# Re-lay a case's pooled worktree as a managed Treehouse slot: <pool>/<slot>/<repo>
# with the pool's state file beside the slot, which is the shape fm-spawn claims
# for its task. Rewrites POOL_DIR to the relocated checkout.
# Simulate Treehouse's lease owner in synthetic pool scenarios. An optional
# world directory also implements recycling the idle slot used by that case.
install_pool_lease_fixture() {  # <fakebin> <slot-path> <lease-file> [<recycle-world>]
  local fakebin=$1 slot=$2 lease=$3 world=${4:-}
  printf '#!/usr/bin/env bash\nslot_path=%q\nlease_file=%q\nworld=%q\n' \
    "$slot" "$lease" "$world" > "$fakebin/treehouse"
  cat >> "$fakebin/treehouse" <<'SH'
case "${1:-}:${2:-}" in
  lease:--help) printf '%s\n' '--lease-holder';;
  status:--help) printf '%s\n' '--json';;
  status:--json)
    holder=$(cat "$lease_file" 2>/dev/null || true)
    [ -z "$holder" ] && lease='' || lease=fixture-lease
    jq -nc --arg path "$slot_path" --arg holder "$holder" --arg lease "$lease" \
      '[{name:"1",status:"available",path:$path,processes:[],lease_holder:$holder,lease_id:$lease}]';;
  lease:1)
    [ "${3:-}" = --lease-holder ] && [ -n "${4:-}" ] && [ ! -s "$lease_file" ] || exit 1
    printf '%s' "$4" > "$lease_file"
    printf '%s\n' "$slot_path";;
  return:*)
    if [ "${3:-}" = --if-lease-holder ]; then
      [ "$(cat "$lease_file" 2>/dev/null)" = "${4:-}" ] || exit 1
    fi
    if [ -n "$world" ]; then
      git -C "$slot_path" switch -q --detach && touch "$world/recycled" || exit 1
    fi
    : > "$lease_file";;
  *) exit 1;;
esac
SH
  chmod +x "$fakebin/treehouse"
}

lay_out_as_pool_slot() {
  local slot_root="$CASE_DIR/slots"
  mkdir -p "$slot_root/1"
  git -C "$PROJECT_DIR" worktree move "$POOL_DIR" "$slot_root/1/project"
  printf '{"worktrees":[{"name":"1","path":"%s"}]}\n' "$slot_root/1/project" \
    > "$slot_root/treehouse-state.json"
  POOL_DIR="$slot_root/1/project"
  SLOT_CLAIM="$slot_root/1/.fm-slot-owner"
  install_pool_lease_fixture "$FAKEBIN_DIR" "$POOL_DIR" "$slot_root/1/fixture-lease"
}

# The spawn side of the slot-owner claim that bin/fm-teardown.sh later reads:
# a launched task's claim names it, a slot that cannot be claimed refuses before
# anything is published, and an abort while the allocation lock is still held
# leaves no claim naming a task with no record.
test_pool_slot_claim_follows_the_spawn_outcome() {
  local rec id out status before

  id='pool-slot-claim-r1'
  rec=$(make_case slot-claim "$id")
  read_case_record "$rec"
  lay_out_as_pool_slot
  out=$(run_spawn "$id" --scout)
  status=$?
  expect_code 0 "$status" "spawn from a Treehouse slot should launch"$'\n'"$out"
  assert_grep "worktree=$POOL_DIR" "$HOME_DIR/state/$id.meta" \
    "spawn did not publish the relocated slot as its worktree"
  [ -f "$SLOT_CLAIM" ] || fail "spawn left its Treehouse slot unclaimed: $out"
  grep -Fxq -- "task=$id" "$SLOT_CLAIM" \
    || fail "the slot claim does not name the spawned task: $(cat "$SLOT_CLAIM")"
  grep -Fxq -- "home=$HOME_DIR" "$SLOT_CLAIM" \
    || fail "the slot claim does not name the spawning home: $(cat "$SLOT_CLAIM")"
  [ "$(cat "$(dirname "$SLOT_CLAIM")/fixture-lease")" = "firstmate:$id" ] \
    || fail "the Treehouse lease does not name the spawned task"

  id='pool-slot-unclaimable-r1'
  rec=$(make_case slot-unclaimable "$id")
  read_case_record "$rec"
  lay_out_as_pool_slot
  mkdir -p "$SLOT_CLAIM"
  before=$(git -C "$POOL_DIR" rev-parse HEAD)
  out=$(run_spawn "$id" --scout)
  status=$?
  [ "$status" -ne 0 ] || fail "spawn launched a worker on a slot it could not claim"
  assert_contains "$out" "could not claim Treehouse pool slot" \
    "spawn did not name the unclaimable slot as the reason"
  assert_contains "$out" "inspect window" \
    "a retained-harness unclaimable-slot refusal must keep its window pointer"
  assert_not_contains "$out" "is closed on exit" \
    "a retained-harness refusal must not claim its window was closed"
  [ -d "$SLOT_CLAIM" ] || fail "spawn replaced the directory blocking its slot claim"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "spawn published a record for an unclaimable slot"
  [ "$(git -C "$POOL_DIR" rev-parse HEAD)" = "$before" ] \
    || fail "spawn moved the slot's HEAD after failing to claim it"

  id='pool-slot-claim-aborted-r1'
  rec=$(make_originless_case slot-claim-aborted "$id")
  read_case_record "$rec"
  lay_out_as_pool_slot
  git -C "$POOL_DIR" config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
  out=$(run_spawn "$id" --mode no-mistakes --yolo off)
  status=$?
  [ "$status" -ne 0 ] || fail "spawn succeeded despite an unusable origin on the slot"
  assert_contains "$out" "could not fetch origin" \
    "the aborted spawn did not refuse on its unusable origin"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "the aborted spawn published task metadata"
  [ ! -e "$SLOT_CLAIM" ] && [ ! -L "$SLOT_CLAIM" ] \
    || fail "the aborted spawn left a slot claim naming a task with no record: $(cat "$SLOT_CLAIM")"
  [ ! -s "$(dirname "$SLOT_CLAIM")/fixture-lease" ] \
    || fail "the aborted spawn left its Treehouse lease reserved"
  pass "a Treehouse slot claim names the launched task, refuses when unclaimable, and is dropped by a locked abort"
}

# A stateful terminal and pool stand-in for the refused-launch sequence. Each
# window is a file recording its stable id and the path its shell sits in; a
# `treehouse get` typed into a window moves it into the lowest slot no live
# window sits in, and a slot stays leased exactly while that window lives -
# the process lease real Treehouse keeps for an interactive acquire.
install_pool_world_tmux() {  # <fakebin> <world-dir> <slot-root>
  local fakebin=$1 world=$2 slots=$3
  mkdir -p "$world"
  cat > "$fakebin/tmux" <<SH
#!/usr/bin/env bash
set -u
world='$world'
slots='$slots'
SH
  cat >> "$fakebin/tmux" <<'SH'
window_name() {  # <target>
  local t=${1#=}
  t=${t#*:}
  t=${t#=}
  case "$t" in
    @*) grep -lxF -- "$t" "$world"/*.id 2>/dev/null | head -n 1 | sed 's|.*/||; s|\.id$||' ;;
    *) printf '%s' "$t" ;;
  esac
}
target= name= cwd= fmt= text=
cmd=${1:-}
[ "$#" -eq 0 ] || shift
while [ "$#" -gt 0 ]; do
  case "$1" in
    -t) target=$2; shift 2 ;;
    -n) name=$2; shift 2 ;;
    -c) cwd=$2; shift 2 ;;
    -F) fmt=$2; shift 2 ;;
    -*) shift ;;
    *) text="$text${text:+ }$1"; shift ;;
  esac
done
case "$cmd" in
  display-message)
    case "$text" in
      *pane_current_path*) cat "$world/$(window_name "$target").path" 2>/dev/null ;;
      *) printf 'firstmate\n' ;;
    esac
    ;;
  list-windows)
    for f in "$world"/*.id; do [ -e "$f" ] || continue; f=${f##*/}; printf '%s\n' "${f%.id}"; done
    ;;
  new-window)
    n=$(( $(cat "$world/.next" 2>/dev/null || echo 0) + 1 ))
    printf '%s\n' "$n" > "$world/.next"
    printf '@%s\n' "$n" > "$world/$name.id"
    printf '%s\n' "$cwd" > "$world/$name.path"
    printf '@%s\n' "$n"
    ;;
  kill-window)
    w=$(window_name "$target")
    rm -f "$world/$w.id" "$world/$w.path"
    ;;
  send-keys)
    case "$text" in
    'treehouse get;'*)
      w=$(window_name "$target")
      if [ -f "$world/full" ]; then
        marker=$(printf '%s\n' "$text" | sed -n "s/.*'\(FM_TREEHOUSE_RESULT_[0-9]*:\)'.*/\1/p")
        printf 'all 1 worktrees are in use or dirty\n%s1\n' "$marker" > "$world/$w.capture"
        exit 0
      fi
      for slot in "$slots"/*/project; do
        grep -qxF -- "$slot" "$world"/*.path 2>/dev/null && continue
        printf '%s\n' "$slot" > "$world/$w.path"
        break
      done
      ;;
    esac
    ;;
  capture-pane) cat "$world/$(window_name "$target").capture" 2>/dev/null || true ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
}

# A launch refused after it claimed its slot must leave the pool and the task
# records exactly as it found them, so a retry of the same task and a later
# second task each land on a slot of their own. A refused launch keeps its
# pre-publication claim is dropped under the allocation lock, but the window
# it opened, and with it the slot's lease, stays for the operator to inspect.
test_refused_launch_keeps_its_window() {
  local rec id out status slot_root world
  id='pool-refused-codex-r1'
  rec=$(make_originless_case refused-codex "$id")
  read_case_record "$rec"
  slot_root="$CASE_DIR/slots"
  mkdir -p "$slot_root/1"
  git -C "$PROJECT_DIR" worktree move "$POOL_DIR" "$slot_root/1/project"
  printf '{"worktrees":[{"name":"1","path":"%s"}]}\n' "$slot_root/1/project" \
    > "$slot_root/treehouse-state.json"
  git -C "$slot_root/1/project" config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
  world="$CASE_DIR/tmux-world"
  install_pool_world_tmux "$FAKEBIN_DIR" "$world" "$slot_root"
  install_pool_lease_fixture "$FAKEBIN_DIR" "$slot_root/1/project" "$slot_root/1/fixture-lease"

  out=$(run_spawn "$id" --harness codex --mode no-mistakes --yolo off)
  status=$?
  [ "$status" -ne 0 ] || fail "a codex launch on a slot with an unusable origin should refuse"
  assert_contains "$out" "could not fetch origin" "the codex refusal message changed"$'\n'"$out"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "the refused codex launch published a task record"
  [ ! -e "$world/fm-$id.id" ] || fail "a refused launch left its newly created window open"
  [ ! -e "$slot_root/1/.fm-slot-owner" ] || fail "the refused codex launch left its slot claim"
  [ ! -s "$slot_root/1/fixture-lease" ] || fail "the refused codex launch left its lease reserved"
  pass "a refused launch closes its new window and releases its slot"
}

# install_isolation_flip_git <fakebin> <worktree>: a git that answers every
# command truthfully except `rev-parse --show-toplevel` on <worktree>, which
# reports a foreign root from its third read on - after the discovery poll's
# two agreeing reads adopted the slot, so only the post-poll isolation check
# sees the worktree stop being isolated.
install_isolation_flip_git() {  # <fakebin> <worktree>
  local fakebin=$1 wt=$2 real_git
  real_git=$(command -v git)
  cat > "$fakebin/git" <<SH
#!/usr/bin/env bash
if [ "\$1" = -C ] && [ "\$2" = '$wt' ] && [ "\$3" = rev-parse ] && [ "\$4" = --show-toplevel ]; then
  n=\$(cat '$fakebin/.toplevel-reads' 2>/dev/null || echo 0)
  n=\$((n + 1))
  printf '%s\n' "\$n" > '$fakebin/.toplevel-reads'
  if [ "\$n" -gt 2 ]; then
    printf '%s\n' '$fakebin'
    exit 0
  fi
fi
exec '$real_git' "\$@"
SH
  chmod +x "$fakebin/git"
}

# The post-poll treehouse-get isolation refusal points the operator at the
# window when that window survives the abort.
test_treehouse_isolation_refusal_points_at_what_survives() {
  local rec id out status
  id='pool-isolation-codex-r1'
  rec=$(make_case isolation-codex "$id")
  read_case_record "$rec"
  fm_test_fake_sleep_noop "$FAKEBIN_DIR"
  install_isolation_flip_git "$FAKEBIN_DIR" "$POOL_DIR"
  out=$(run_spawn "$id" --harness codex --mode no-mistakes --yolo off)
  status=$?
  [ "$status" -ne 0 ] || fail "a codex spawn whose slot stopped being isolated should refuse"
  assert_contains "$out" "treehouse get did not yield an isolated worktree" \
    "the codex spawn did not refuse on the post-poll isolation check"$'\n'"$out"
  assert_contains "$out" "refusing to launch to avoid tangling the primary checkout. Inspect target firstmate:fm-$id" \
    "a retained-harness isolation refusal must keep main's window pointer"$'\n'"$out"
  assert_not_contains "$out" "is closed on exit" \
    "a retained-harness isolation refusal must not claim its window was closed"


}

publish_feature_branch() { # <branch>
  git -C "$CASE_DIR/publisher" checkout --quiet -b "$1"
  printf 'only on %s\n' "$1" > "$CASE_DIR/publisher/feature-only.txt"
  git -C "$CASE_DIR/publisher" add feature-only.txt
  git -C "$CASE_DIR/publisher" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm feature
  git -C "$CASE_DIR/publisher" push --quiet origin "$1"
}

brief_with_base() { # <id> <base> [<intent>]
  fm_test_spawn_brief "$HOME_DIR" "$1" ${3:+"$3"}
  printf '\n# Setup\nYou are in a disposable git worktree of project, at a detached HEAD on a clean copy of its base branch.\nBase branch: %s\n' "$2" >> "$HOME_DIR/data/$1/brief.md"
}

test_named_base_branch_starts_from_that_branch() {
  local rec id out status kind
  for kind in ship scout; do
    id="pool-named-base-$kind-r1"
    rec=$(make_case "named-base-$kind" "$id")
    read_case_record "$rec"
    publish_feature_branch feature/hub
    brief_with_base "$id" feature/hub
    if [ "$kind" = ship ]; then
      out=$(run_spawn "$id" --mode direct-PR --yolo off --base-branch feature/hub)
    else
      out=$(run_spawn "$id" --scout --base-branch feature/hub)
    fi
    status=$?
    expect_code 0 "$status" "a $kind spawn with a matching base branch should launch"$'\n'"$out"
    [ "$(git -C "$POOL_DIR" rev-parse HEAD)" = "$(git -C "$POOL_DIR" rev-parse origin/feature/hub)" ] \
      || fail "the $kind copy did not start from origin/feature/hub"
    assert_grep 'only on feature/hub' "$POOL_DIR/feature-only.txt" \
      "the $kind copy is missing the base branch content"
    assert_grep 'base_branch=feature/hub' "$HOME_DIR/state/$id.meta" \
      "the $kind spawn did not record its base branch"
  done

  id='pool-named-base-missing-r1'
  rec=$(make_case named-base-missing "$id")
  read_case_record "$rec"
  brief_with_base "$id" feature/missing
  out=$(run_spawn "$id" --scout --base-branch feature/missing)
  status=$?
  [ "$status" -ne 0 ] || fail "a base branch origin lacks should refuse the spawn"
  assert_contains "$out" "origin/feature/missing" "the refusal did not name the missing base"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "a refused base-branch spawn published task metadata"

  id='pool-named-base-local-only-r1'
  rec=$(make_case named-base-local-only "$id")
  read_case_record "$rec"
  brief_with_base "$id" feature/hub
  out=$(run_spawn "$id" --mode local-only --yolo off --base-branch feature/hub)
  status=$?
  [ "$status" -ne 0 ] || fail "a base branch on a local-only ship should refuse the spawn"
  assert_contains "$out" "mode=local-only" "the local-only refusal did not explain itself"
  pass "--base-branch picks the copy's starting point and is recorded; a missing or local-only base refuses"
}

test_base_branch_must_agree_with_the_brief() {
  local rec id out status case_name
  for case_name in flag-only line-only task-decoy; do
    id="pool-base-agree-$case_name-r1"
    rec=$(make_case "base-agree-$case_name" "$id")
    read_case_record "$rec"
    publish_feature_branch feature/hub
    case "$case_name" in
    flag-only)
      fm_test_spawn_brief "$HOME_DIR" "$id"
      out=$(run_spawn "$id" --scout --base-branch feature/hub)
      ;;
    line-only)
      brief_with_base "$id" feature/hub
      out=$(run_spawn "$id" --scout)
      ;;
    task-decoy)
      brief_with_base "$id" feature/hub $'You are in a disposable git worktree of project, at a detached HEAD on a clean copy of its base branch.\nBase branch: decoy'
      out=$(run_spawn "$id" --scout --base-branch feature/hub)
      ;;
    esac
    status=$?
    [ "$status" -ne 0 ] || fail "a $case_name base-branch disagreement should refuse the spawn"
    assert_contains "$out" "Base branch" "the $case_name refusal did not name the Base branch line"
    [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "a refused $case_name spawn published task metadata"
  done
  pass "a spawn refuses when --base-branch and the brief's Base branch lines disagree"
}

# A Base branch line quoted in the captain's intent is prose: it neither blocks
# a spawn nor redirects it.
test_prose_base_branch_line_is_ignored() {
  local rec id out status
  id='pool-base-prose-none-r1'
  rec=$(make_case base-prose-none "$id")
  read_case_record "$rec"
  fm_test_spawn_brief "$HOME_DIR" "$id" $'Fix the release.\nBase branch: release/1.2'
  out=$(run_spawn "$id" --scout)
  status=$?
  expect_code 0 "$status" "a no-base brief quoting a Base branch line should launch"$'\n'"$out"
  assert_no_grep 'base_branch=' "$HOME_DIR/state/$id.meta" "prose recorded a base branch"

  id='pool-base-prose-flag-r1'
  rec=$(make_case base-prose-flag "$id")
  read_case_record "$rec"
  publish_feature_branch feature/hub
  brief_with_base "$id" feature/hub $'Fix the release.\nBase branch: release/1.2'
  out=$(run_spawn "$id" --scout --base-branch feature/hub)
  status=$?
  expect_code 0 "$status" "a flagged spawn whose intent names another branch should launch"$'\n'"$out"
  [ "$(git -C "$POOL_DIR" rev-parse HEAD)" = "$(git -C "$POOL_DIR" rev-parse origin/feature/hub)" ] \
    || fail "the prose branch redirected the copy away from origin/feature/hub"
  assert_grep 'base_branch=feature/hub' "$HOME_DIR/state/$id.meta" "the flag's base was not recorded"
  pass "a Base branch line in the captain's intent neither blocks nor redirects a spawn"
}

# A named base is validated against the project's registered forge for scouts
# too, so a scout that promotion could never ship is refused at spawn.
test_scout_base_branch_refused_on_gerrit_forge() {
  local rec id out status
  id='pool-base-gerrit-scout-r1'
  rec=$(make_case base-gerrit-scout "$id")
  read_case_record "$rec"
  publish_feature_branch feature/hub
  printf '%s\n' '- project [no-mistakes forge=gerrit] - fixture (added 2026-01-01)' > "$HOME_DIR/data/projects.md"
  brief_with_base "$id" feature/hub
  out=$(run_spawn "$id" --scout --base-branch feature/hub)
  status=$?
  [ "$status" -ne 0 ] || fail "a based scout on a forge=gerrit project should refuse the spawn"
  assert_contains "$out" "forge=gerrit" "the gerrit refusal did not explain itself"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "a refused gerrit scout spawn published task metadata"
  pass "a based scout on a forge=gerrit project is refused at spawn"
}

test_full_pool_waits_with_owner_diagnosis() {
  local rec id out status slot_root world saved last
  id="pool-recycle-dispatch"
  rec=$(make_originless_case recycle-dispatch "$id")
  read_case_record "$rec"
  slot_root="$CASE_DIR/slots"
  mkdir -p "$slot_root/1"
  git -C "$PROJECT_DIR" worktree move "$POOL_DIR" "$slot_root/1/project"
  POOL_DIR="$slot_root/1/project"
  printf '{"worktrees":[{"name":"1","path":"%s"}]}\n' "$POOL_DIR" > "$slot_root/treehouse-state.json"
  git -C "$POOL_DIR" switch -q --detach
  git -C "$POOL_DIR" -c user.name=Fixture -c user.email=fixture@example.invalid commit -q --allow-empty -m saved
  saved=$(git -C "$POOL_DIR" rev-parse HEAD)
  printf 'task=parked-owner\nhome=%s\n' "$HOME_DIR" > "$slot_root/1/.fm-slot-owner"
  world="$CASE_DIR/tmux-world"
  install_pool_world_tmux "$FAKEBIN_DIR" "$world" "$slot_root"
  : > "$world/full"
  install_pool_lease_fixture "$FAKEBIN_DIR" "$POOL_DIR" "$slot_root/1/fixture-lease" "$world"
  fm_test_fake_sleep_noop "$FAKEBIN_DIR"
  out=$(FM_MODEL_CATEGORY_OVERRIDE=1 run_spawn "$id" --scout)
  status=$?
  expect_code 75 "$status" "dispatch did not wait for an exhausted pool: $out"
  assert_contains "$out" "all 1 worktrees are in use or dirty" "dispatch omitted the Treehouse failure"
  last=$(printf '%s\n' "$out" | tail -n 1)
  assert_contains "$last" 'Firstmate owner parked-owner' 'dispatch lost the owner in its supervisor summary'
  assert_contains "$last" "HEAD $saved has no preserving ref" 'dispatch lost the unreferenced HEAD in its supervisor summary'
  [ "$(git -C "$POOL_DIR" rev-parse HEAD)" = "$saved" ] || fail "dispatch moved the unreferenced commit"
  assert_grep 'task=parked-owner' "$slot_root/1/.fm-slot-owner" "dispatch lost the slot owner"
  [ ! -e "$world/recycled" ] || fail "dispatch returned a pool slot"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "dispatch published a task after exhaustion"
  assert_present "$HOME_DIR/state/$id.spawn-deferred" "dispatch lost the deferred invocation"
  assert_grep 'Firstmate owner parked-owner' "$HOME_DIR/state/$id.spawn-deferred.reason" "the saved reason lost the owner"
  assert_grep "HEAD $saved has no preserving ref" "$HOME_DIR/state/$id.dispatch-wait" "the dispatch wait lost the orphaned HEAD"
  assert_grep 'treehouse-slot-available' "$HOME_DIR/state/$id.dispatch-wait" "dispatch lost the native retry trigger"

  # Even when Treehouse yields the path, Firstmate still owns the claim decision.
  git -C "$PROJECT_DIR" update-ref refs/heads/saved "$saved"
  rm "$world/full"
  out=$(FM_MODEL_CATEGORY_OVERRIDE=1 run_spawn "$id" --scout)
  status=$?
  [ "$status" -ne 0 ] || fail "dispatch accepted a yielded slot with another owner"
  assert_contains "$(printf '%s\n' "$out" | tail -n 1)" 'Firstmate owner parked-owner' 'yielded slot lost its owner in the refusal'
  assert_grep 'task=parked-owner' "$slot_root/1/.fm-slot-owner" "dispatch replaced the existing owner"
  [ ! -s "$slot_root/1/fixture-lease" ] || fail "dispatch leased a yielded slot with another owner"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "dispatch published a task in a slot with another owner"
  pass "dispatch preserves and names the owner of exhausted and yielded Treehouse slots"
}

if [ "${FM_SPAWN_POOL_EXHAUSTION_ONLY:-0}" = 1 ]; then
  test_full_pool_waits_with_owner_diagnosis
  exit 0
fi

test_existing_and_new_task_copies_remain_reserved() {
  local dir="$TMP_ROOT/reservation" home project pool fakebin failed_bin treehouse a b c d mate out status
  treehouse=$(command -v treehouse) || { echo '# skip: treehouse unavailable'; return; }
  home="$dir/home"; project="$dir/project"; pool="$dir/pool"
  mkdir -p "$home/data" "$home/projects" "$home/state" "$home/config" "$project" "$pool"
  printf 'codex\n' > "$home/config/crew-harness"
  git -C "$project" init -q -b main
  configure_fixture_identity "$project"
  printf 'base\n' > "$project/base"
  git -C "$project" add base
  git -C "$project" commit -qm initial
  a=$(cd "$project" && "$treehouse" --root "$pool" get --lease --no-fetch --lease-holder setup-a) || fail 'could not create A'
  b=$(cd "$project" && "$treehouse" --root "$pool" get --lease --no-fetch --lease-holder setup-b) || fail 'could not create B'
  (cd "$project" && "$treehouse" --root "$pool" return --force "$a" && "$treehouse" --root "$pool" return --force "$b") >/dev/null || fail 'could not prepare old copies'
  printf 'kind=ship\nproject=%s\nworktree=%s\n' "$project" "$a" > "$home/state/old-a.meta"
  printf 'park_phase=parked\n' > "$home/state/old-a.parked"
  printf 'kind=ship\nproject=%s\nworktree=%s\n' "$project" "$a" > "$home/state/stale.meta"
  fm_test_spawn_brief "$home" new-b
  touch "$home/state/.last-watcher-beat"
  fakebin=$(make_spawn_fakebin "$dir/fake")
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" != status ] || [ "${2:-}" != --json ] || printf 'status\n' >> "${FM_TEST_TREEHOUSE_LOG:-/dev/null}"
exec "$FM_TEST_TREEHOUSE" --root "$FM_TEST_TREEHOUSE_ROOT" "$@"
SH
  chmod +x "$fakebin/treehouse"
  mkdir -p "$home/user-home"
  out=$(FM_TEST_TREEHOUSE="$treehouse" FM_TEST_TREEHOUSE_ROOT="$pool" \
    FM_HOME="$home" HOME="$home/user-home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_PROJECTS_OVERRIDE="$home/projects" \
    FM_CONFIG_OVERRIDE="$home/config" FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$b" \
    TMUX='fake,1,0' PATH="$fakebin:$PATH" \
    "${FM_TEST_SPAWN_UNDER_TEST:-$ROOT/bin/fm-spawn.sh}" new-b "$project" --mode local-only --yolo off \
    --harness codex --model gpt-6.1-sol --effort low 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail 'spawn accepted an unclaimed copy named by two tasks'
  assert_contains "$out" 'multiple tasks name unclaimed Treehouse slot' 'ambiguous old records must refuse before allocation'
  [ ! -e "$home/state/new-b.meta" ] || fail 'ambiguous records published a worker'
  printf 'task=old-a\nhome=%s\n' "$home" > "$(dirname "$a")/.fm-slot-owner"
  (cd "$project" && "$treehouse" --root "$pool" lease 1 --lease-holder setup-a && "$treehouse" --root "$pool" lease 2 --lease-holder setup-b) >/dev/null || fail 'could not protect slots while preparing a secondmate'
  mate=$(cd "$project" && "$treehouse" --root "$pool" get --lease --no-fetch --lease-holder mate-home) || fail 'could not prepare a secondmate home'
  d=$(cd "$project" && "$treehouse" --root "$pool" get --lease --no-fetch --lease-holder setup-d) || fail 'could not create D'
  (cd "$project" && "$treehouse" --root "$pool" return --force "$a" && "$treehouse" --root "$pool" return --force "$b" &&
    "$treehouse" --root "$pool" return --force "$d") >/dev/null || fail 'could not restore task slots'
  printf 'kind=secondmate\nproject=%s\nworktree=%s\n' "$project" "$mate" > "$home/state/mate.meta"
  # A second recorded copy shows the pass reading the pool once, not per copy.
  printf 'kind=ship\nproject=%s\nworktree=%s\n' "$project" "$d" > "$home/state/old-d.meta"
  printf 'park_phase=parked\n' > "$home/state/old-d.parked"
  printf 'task=old-d\nhome=%s\n' "$home" > "$(dirname "$d")/.fm-slot-owner"
  : > "$dir/status.log"
  out=$(FM_TEST_TREEHOUSE="$treehouse" FM_TEST_TREEHOUSE_ROOT="$pool" FM_TEST_TREEHOUSE_LOG="$dir/status.log" \
    FM_HOME="$home" HOME="$home/user-home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_PROJECTS_OVERRIDE="$home/projects" \
    FM_CONFIG_OVERRIDE="$home/config" FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$b" \
    TMUX='fake,1,0' PATH="$fakebin:$PATH" \
    "${FM_TEST_SPAWN_UNDER_TEST:-$ROOT/bin/fm-spawn.sh}" new-b "$project" --mode local-only --yolo off \
    --harness codex --model gpt-6.1-sol --effort low 2>&1)
  status=$?
  expect_code 0 "$status" "spawn should reserve both task copies"$'\n'"$out"
  out=$(cd "$project" && "$treehouse" --root "$pool" status --json) || fail 'could not inspect reservations'
  printf '%s' "$out" | jq -e --arg a "$a" --arg b "$b" --arg d "$d" --arg mate "$mate" \
    'any(.[]; .path == $a and .lease_holder == "firstmate:old-a") and any(.[]; .path == $d and .lease_holder == "firstmate:old-d") and any(.[]; .path == $b and .lease_holder == "firstmate:new-b") and any(.[]; .path == $mate and .lease_holder == "mate-home")' >/dev/null \
    || fail 'task copies and the secondmate home must keep their own durable reservations'
  [ "$(wc -l < "$dir/status.log" | tr -d ' ')" -le 2 ] ||
    fail "the recorded copies were not reserved from one pool listing: $(wc -l < "$dir/status.log") listings"
  c=$(cd "$project" && "$treehouse" --root "$pool" get --lease --no-fetch --lease-holder setup-c) || fail 'could not create C'
  (cd "$project" && "$treehouse" --root "$pool" return --force "$c") >/dev/null || fail 'could not prepare C'
  git -C "$project" config --unset user.name
  git -C "$project" config --unset user.email
  fm_test_spawn_brief "$home" failed-c
  failed_bin=$(make_spawn_fakebin "$dir/failed")
  cp "$fakebin/treehouse" "$failed_bin/treehouse"
  out=$(FM_TEST_TREEHOUSE="$treehouse" FM_TEST_TREEHOUSE_ROOT="$pool" \
    FM_HOME="$home" HOME="$home/user-home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_PROJECTS_OVERRIDE="$home/projects" \
    FM_CONFIG_OVERRIDE="$home/config" FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$c" \
    TMUX='fake,1,0' PATH="$failed_bin:$PATH" \
    "${FM_TEST_SPAWN_UNDER_TEST:-$ROOT/bin/fm-spawn.sh}" failed-c "$project" --mode local-only --yolo off \
    --harness codex --model gpt-6.1-sol --effort low 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail 'spawn unexpectedly accepted a missing Git identity'
  assert_contains "$out" 'configure public git user.name and user.email' 'failed spawn must reach the Git identity check'
  out=$(cd "$project" && "$treehouse" --root "$pool" status --json) || fail 'could not inspect failed spawn'
  printf '%s' "$out" | jq -e --arg a "$a" --arg b "$b" --arg c "$c" \
    'any(.[]; .path == $a and .lease_holder == "firstmate:old-a") and any(.[]; .path == $b and .lease_holder == "firstmate:new-b") and any(.[]; .path == $c and (.lease_id // "") == "")' >/dev/null \
    || fail 'failed spawn must release only its own reservation'
  [ ! -e "$(dirname "$c")/.fm-slot-owner" ] || fail 'failed spawn left its owner claim'
  pass 'spawn reserves an existing parked task and the new task before allocation can reuse them'
}

test_local_commit_pin_without_fetch() {
  local id='pool-offline-existing' rec task_head out before after
  rec=$(make_case pinned "$id")
  read_case_record "$rec"
  git -C "$PROJECT_DIR" remote set-url origin https://unused.invalid/project.git
  git -C "$PROJECT_DIR" checkout -qb "fm/$id"
  git -C "$PROJECT_DIR" commit -q --allow-empty -m 'preserved worker change'
  task_head=$(git -C "$PROJECT_DIR" rev-parse HEAD)
  git -C "$PROJECT_DIR" checkout -q main

  out=$(GIT_ALLOW_PROTOCOL='file' run_spawn "$id" --mode local-only --yolo off --local-base-commit "$INITIAL_SHA")
  expect_code 1 "$?" "a prior task tip must not be silently replaced with the default branch"
  assert_contains "$out" "refusing stale launch" "no clear stale-pin refusal"
  [ ! -f "$HOME_DIR/state/$id.meta" ] || fail "stale pin started a worker"

  printf 'pending edit\n' >> "$POOL_DIR/README.md"
  out=$(GIT_ALLOW_PROTOCOL='file' run_spawn "$id" --mode local-only --yolo off --local-base-commit "$task_head")
  expect_code 1 "$?" "a dirty slot must refuse the pinned launch"
  assert_contains "$out" "not clean" "missing dirty slot refusal"
  assert_grep 'pending edit' "$POOL_DIR/README.md" "pinned launch discarded an edit"
  git -C "$POOL_DIR" restore README.md

  out=$(GIT_ALLOW_PROTOCOL='file' run_spawn "$id" --mode local-only --yolo off --local-base-commit "$task_head")
  expect_code 0 "$?" "offline launch from reviewed task commit"$'\n'"$out"
  assert_contains "$out" "verified local base refs/heads/fm/$id at $task_head" "task pin was not checked"
  [ "$(git -C "$POOL_DIR" rev-parse HEAD)" = "$task_head" ] || fail "wrong task checkout"
  [ "$(git -C "$PROJECT_DIR" rev-parse main)" = "$INITIAL_SHA" ] || fail "local main moved"

  id='pool-offline-new'
  rec=$(make_case pinned-new "$id" trunk)
  read_case_record "$rec"
  git -C "$PROJECT_DIR" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/trunk
  git -C "$PROJECT_DIR" remote set-url origin https://unused.invalid/project.git
  before=$(git -C "$PROJECT_DIR" rev-parse trunk)
  out=$(GIT_ALLOW_PROTOCOL='file' run_spawn "$id" --mode direct-PR --yolo off --local-base-commit "$before")
  expect_code 1 "$?" "remote delivery must not use a local commit pin"
  assert_contains "$out" "fresh local-only ship" "missing delivery mode refusal"
  after=$(git -C "$PROJECT_DIR" commit-tree "$before^{tree}" -p "$before" -m 'default branch moved during the deferral') ||
    fail 'could not move the default branch'
  git -C "$PROJECT_DIR" update-ref refs/heads/trunk "$after" "$before" || fail 'could not move the default branch'
  out=$(GIT_ALLOW_PROTOCOL='file' run_spawn "$id" --mode local-only --yolo off --local-base-commit="$before")
  expect_code 1 "$?" "an ordinary launch followed a moved default branch"$'\n'"$out"
  assert_contains "$out" "refusing stale launch" "no stale-pin refusal for an ordinary launch"
  {
    (cd "$PROJECT_DIR" && pwd -P)
    printf '%s\0' "$id" "$PROJECT_DIR" --model codex-test --effort high --mode local-only --yolo off --local-base-commit="$before"
  } > "$HOME_DIR/state/$id.spawn-deferred"
  out=$(GIT_ALLOW_PROTOCOL='file' FM_AUTODISPATCH=1 FM_SPAWN_DEFERRED_RETRY=1 \
    run_spawn "$id" --mode local-only --yolo off --local-base-commit="$before")
  expect_code 0 "$?" "a deferred launch did not follow its default branch forward"$'\n'"$out"
  assert_contains "$out" "deferred launch moves its pinned base $before forward to $after" "missing forward note"
  assert_contains "$out" "verified local base refs/heads/trunk at $after" "default pin was not checked"
  [ "$(git -C "$POOL_DIR" rev-parse HEAD)" = "$after" ] || fail "deferred launch did not start from the moved default branch"
  assert_grep "worktree=$POOL_DIR" "$HOME_DIR/state/$id.meta" "worker was not launched in the slot"
  pass "pinned local ships start offline, preserve task heads, refuse stale pins or dirty slots, and deferred new tasks follow their default branch"
}

test_pinned_acquisition_skips_fetch() {
  local id=pool-pinned-codex rec state pin out acquisition provider_args
  rec=$(make_case pin-provider "$id" trunk)
  read_case_record "$rec"
  state="$HOME_DIR/state"
  git -C "$PROJECT_DIR" commit -q --allow-empty -m 'Reviewable local base'
  pin=$(git -C "$PROJECT_DIR" rev-parse HEAD)
  [ "$(git -C "$POOL_DIR" rev-parse HEAD)" != "$pin" ] || fail 'fixture pool is already at the pin'
  git -C "$PROJECT_DIR" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/trunk
  git -C "$PROJECT_DIR" remote set-url origin https://unused.invalid/project.git
  mv "$FAKEBIN_DIR/tmux" "$FAKEBIN_DIR/tmux-fixture"
  cat > "$FAKEBIN_DIR/tmux" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = capture-pane ] && [ -n "${FM_STARTUP_DIALOGS_ALERT_ID:-}" ]; then
  printf '%s\n' 'Working (esc to interrupt)'
  exit 0
fi
exec "$(dirname "$0")/tmux-fixture" "$@"
SH
  cat > "$FAKEBIN_DIR/treehouse" <<'SH'
#!/usr/bin/env bash
if [ -n "${FM_FAKE_TREEHOUSE_ARGS:-}" ]; then
  printf '%s\n' "$@" >> "$FM_FAKE_TREEHOUSE_ARGS"
fi
SH
  chmod +x "$FAKEBIN_DIR/tmux" "$FAKEBIN_DIR/treehouse"
  out=$(GIT_ALLOW_PROTOCOL=file GIT_TRACE2_EVENT="$CASE_DIR/git-trace.jsonl" \
    FM_FAKE_PANE_LOG="$CASE_DIR/pane.log" \
    run_spawn "$id" --harness codex --mode local-only --yolo off \
    --local-base-commit "$pin") || fail "pinned Codex spawn failed: $out"
  acquisition=$(grep -E '^treehouse get( |;)' "$CASE_DIR/pane.log") || fail 'missing Treehouse acquisition in the pane'
  FM_FAKE_TREEHOUSE_ARGS="$CASE_DIR/treehouse-args" PATH="$FAKEBIN_DIR:$PATH" \
    bash -c "$acquisition" >/dev/null || fail 'could not run the captured Treehouse acquisition'
  provider_args=$(cat "$CASE_DIR/treehouse-args") || fail 'Treehouse provider received no arguments'
  [ "$provider_args" = $'get\n--no-fetch' ] ||
    fail "pinned acquisition must call Treehouse with get --no-fetch, got: $provider_args"
  assert_contains "$out" "verified local base refs/heads/trunk at $pin" 'requested pin was not verified'
  [ "$(git -C "$POOL_DIR" rev-parse HEAD)" = "$pin" ] || fail 'Codex did not start at the pinned local commit'
  [ "$(git -C "$PROJECT_DIR" rev-parse trunk)" = "$pin" ] || fail 'spawn moved the local branch'
  assert_grep 'harness=codex' "$state/$id.meta" 'missing Codex worker identity'
  assert_grep 'mode=local-only' "$state/$id.meta" 'spawn changed delivery mode'
  assert_grep "worktree=$POOL_DIR" "$state/$id.meta" 'spawn recorded another pool slot'
  [ "$(grep -c '^spawn_gen=.' "$state/$id.meta")" = 1 ] || fail 'expected one worker generation'
  python3 - "$CASE_DIR/git-trace.jsonl" <<'PY' || fail 'pinned launch attempted to contact origin'
import json
from pathlib import Path
import sys

events = [json.loads(line) for line in Path(sys.argv[1]).read_text().splitlines()]
commands = {event.get("name") for event in events if event["event"] == "cmd_name"}
assert "checkout" in commands, commands
assert not commands.intersection({"fetch", "pull", "push", "clone", "ls-remote", "remote-https"}), commands
assert not any(event["event"] == "child_start" and
               any("unused.invalid" in arg or "remote-https" in arg for arg in event.get("argv", ()))
               for event in events)
PY
  printf '# treehouse=get --no-fetch pin=%s origin-contact=0 generations=1\n' "$pin"
  pass 'pinned Codex acquisition passes no-fetch to the provider and records the native ship'
}

test_preserved_branch_bypasses_the_default_base() {
  local mode id branch ref saved out recorded status
  for mode in saved legacy; do
    id="pool-preserved-$mode"
    branch="fm/$id"
    ref="refs/heads/$branch"
    read_case_record "$(make_case "$mode" "$id")"
    git -C "$POOL_DIR" switch -qc "$branch" || fail "could not create saved branch"
    printf 'saved work\n' > "$POOL_DIR/saved.txt"
    git -C "$POOL_DIR" add saved.txt
    git -C "$POOL_DIR" commit -qm saved
    saved=$(git -C "$POOL_DIR" rev-parse HEAD)
    git -C "$POOL_DIR" switch -q --detach "$INITIAL_SHA"
    # shellcheck disable=SC2016 # Backticks delimit the literal command in the brief.
    printf '\n# Setup\n1. First action: create your branch: `git checkout -b %s --`\n\nShip branch: %s\n' \
      "$branch" "$branch" >> "$HOME_DIR/data/$id/brief.md"
    printf '# Backlog\n\n## In flight\n\n## Queued\n\n## Done\n' > "$HOME_DIR/data/backlog.md"
    tasks-axi add "$id" 'Resume the saved branch' --kind ship --file "$HOME_DIR/data/backlog.md" >/dev/null ||
      fail "could not queue preserved task"
    tasks-axi update "$id" --body "Preserved work: preserved-branch:$branch; remaining: tests" \
      --file "$HOME_DIR/data/backlog.md" >/dev/null || fail "could not seed preserved work note"
    if [ "$mode" = saved ]; then
      recorded=$(git -C "$PROJECT_DIR" rev-parse --path-format=absolute --git-common-dir)
      jq -cn --arg repo "$recorded" --arg branch "$branch" --arg head "$saved" \
        '{schema:"fm-preserved-branch.v1", repo:$repo, branch:$branch, head:$head, spawn_gen:"preserving-worker"}' \
        > "$HOME_DIR/data/$id/preserved-branch.json"
      git -C "$PROJECT_DIR" tag "$branch" "$saved"
      git -C "$PROJECT_DIR" update-ref -d "$ref" "$saved"
      status=0
      out=$(run_spawn "$id" --mode local-only --yolo off) || status=$?
      expect_code 1 "$status" "spawn should refuse a missing local branch with a same-named tag"
      assert_contains "$out" "missing preserved local branch" "spawn did not identify the absent branch"
      git -C "$PROJECT_DIR" update-ref "$ref" "$INITIAL_SHA"
      status=0
      out=$(run_spawn "$id" --mode local-only --yolo off) || status=$?
      expect_code 1 "$status" "spawn should refuse a moved branch"
      assert_contains "$out" "was saved at $saved but now points to $INITIAL_SHA" "spawn did not name the two tips"
      assert_absent "$HOME_DIR/state/$id.meta" "refused spawn wrote task metadata"
      git -C "$PROJECT_DIR" update-ref "$ref" "$saved" "$INITIAL_SHA"
      printf 'unsaved\n' > "$POOL_DIR/unsaved.txt"
      status=0
      out=$(run_spawn "$id" --mode local-only --yolo off) || status=$?
      expect_code 1 "$status" "spawn should refuse to repurpose a dirty pooled worktree"
      assert_grep 'unsaved' "$POOL_DIR/unsaved.txt" "refused spawn lost working-tree changes"
      rm -- "$POOL_DIR/unsaved.txt"
    fi
    out=$(run_spawn "$id" --mode local-only --yolo off) || fail "saved branch could not dispatch: $out"
    [ "$(git -C "$POOL_DIR" symbolic-ref HEAD)" = "$ref" ] || fail "spawn left the saved branch detached"
    [ "$(git -C "$POOL_DIR" rev-parse HEAD)" = "$saved" ] || fail "spawn changed the saved tip"
    git -C "$POOL_DIR" commit -q --allow-empty -m continued
    [ "$(git -C "$PROJECT_DIR" rev-parse "$ref^")" = "$saved" ] || fail "new commit did not extend the saved branch"
    assert_grep "already on preserved branch" "$HOME_DIR/data/$id/launch-brief.md" "worker was not told its branch already exists"
    pass "spawn binds the $mode branch before launch"
  done
}

if [ "${FM_SPAWN_PRESERVED_BRANCH_ONLY:-0}" = 1 ]; then
  test_preserved_branch_bypasses_the_default_base
  exit 0
fi
if [ "${FM_SPAWN_PIN_ACQUISITION_ONLY:-0}" = 1 ]; then
  test_pinned_acquisition_skips_fetch
  exit 0
fi
if [ "${FM_SPAWN_LOCAL_PIN_ONLY:-0}" = 1 ]; then
  test_local_commit_pin_without_fetch
  exit 0
fi
if [ "${FM_SPAWN_RESERVATION_ONLY:-0}" = 1 ]; then
  test_existing_and_new_task_copies_remain_reserved
  exit 0
fi
test_local_commit_pin_without_fetch
test_preserved_branch_bypasses_the_default_base
test_pinned_acquisition_skips_fetch
test_existing_and_new_task_copies_remain_reserved
test_remote_seeded_home_spawns_from_treehouse_pool
test_pool_slot_claim_follows_the_spawn_outcome
test_full_pool_waits_with_owner_diagnosis
test_refused_launch_keeps_its_window
test_treehouse_isolation_refusal_points_at_what_survives
test_linked_spawning_home_rejects_primary_before_refresh
test_stale_pool_base_refreshes_before_branching
test_named_base_branch_starts_from_that_branch
test_base_branch_must_agree_with_the_brief
test_prose_base_branch_line_is_ignored
test_scout_base_branch_refused_on_gerrit_forge
test_non_main_default_branch_refreshes_before_branching
test_direct_pr_and_scout_refresh_before_launch
test_local_only_starts_from_the_local_branch
test_dirty_pool_refuses_without_discarding_work
test_unresolved_remote_default_refuses_pool
test_unreachable_origin_refuses_stale_pool_base
test_originless_pool_launches_without_a_freshness_fetch
test_originless_dirty_pool_refuses_without_discarding_work
test_origin_config_without_url_refuses_pool
test_empty_origin_config_section_refuses_pool
test_empty_only_included_origin_config_section_launches_pool
test_inactive_conditional_origin_include_launches_pool
test_stale_submodule_pin_explains_itself
test_unpushed_submodule_commit_is_still_uncommitted_work
test_work_inside_submodule_is_still_uncommitted_work
test_stale_pin_carrying_real_work_is_not_called_stale
test_stale_pin_beside_other_dirt_reports_one_verdict

echo "# all fm-spawn-pool-base-freshen tests passed"
