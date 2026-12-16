#!/usr/bin/env bash
# Regression test for the fm-spawn.sh treehouse-get worktree-detection settle
# loop after `treehouse get` in bin/fm-spawn.sh.
#
# On some tmux/WSL setups a brand-new window's pane_current_path transiently
# reports a stale, unrelated-but-real path on the very first poll, before the
# pane actually settles into the worktree treehouse get moved it to. That stale
# path still passes the loop's "differs from the project" check and
# validate_spawn_worktree's "is a real, distinct worktree" check (it IS a real
# git checkout, just the wrong one), so a naive single-read loop silently
# records the wrong worktree= in state/<id>.meta. This test simulates that
# transient-then-settled pane_current_path sequence with a fake tmux and
# asserts the recorded worktree resolves to the real, settled worktree, never
# the stale first read.
#
# The same loop has a second transient to survive: `treehouse get` reports the
# REPOSITORY's primary checkout as its own cwd while it is still preparing a
# slot. From a linked spawning home that path is not the project, so a poll
# comparing only against the project adopted it and the isolation guard then
# refused the launch. The cases below cover both the transient and the pane
# that never leaves the primary at all.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-worktree-settle)

# make_settle_fakebin <dir> builds a fake tmux whose `#{pane_current_path}`
# query returns FM_FAKE_PANE_STALE for the first FM_FAKE_PANE_STALE_READS
# calls, then FM_FAKE_PANE_PATH forever after - reproducing a pane that
# transiently reports a stale cwd before settling into the real worktree.
make_settle_fakebin() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
window_file="${FM_FAKE_PANE_COUNTFILE:?FM_FAKE_PANE_COUNTFILE unset}.window"
countfile="${FM_FAKE_PANE_COUNTFILE:?FM_FAKE_PANE_COUNTFILE unset}"
case "$*" in
  *"#{pane_current_path}"*)
    countfile="${FM_FAKE_PANE_COUNTFILE:?FM_FAKE_PANE_COUNTFILE unset}"
    n=0
    [ -f "$countfile" ] && n=$(cat "$countfile")
    n=$((n + 1))
    printf '%s\n' "$n" > "$countfile"
    if [ "$n" -le "${FM_FAKE_PANE_STALE_READS:-0}" ]; then
      printf '%s\n' "${FM_FAKE_PANE_STALE:-}"
    else
      printf '%s\n' "${FM_FAKE_PANE_PATH:-}"
    fi
    exit 0
    ;;
  *"#{pane_tty}"*) printf '/dev/n18-preparing\n'; exit 0 ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  list-windows) [ ! -s "$window_file" ] || cat "$window_file"; exit 0 ;;
  new-window)
    name=
    previous=
    for arg in "$@"; do
      [ "$previous" = -n ] && name=$arg
      previous=$arg
    done
    printf '%s\n' "$name" > "$window_file"
    exit 0 ;;
  kill-window) : > "$window_file"; exit 0 ;;
  has-session|new-session) exit 0 ;;
  send-keys)
    if [ "${FM_FAKE_TREEHOUSE_FAIL:-0}" = 1 ]; then
      marker=$(printf '%s\n' "$*" | sed -n "s/.*'\(FM_TREEHOUSE_RESULT_[0-9]*:\)'.*/\1/p")
      [ -z "$marker" ] || printf '%s\n%s23\n' "${FM_FAKE_TREEHOUSE_ERROR:-all 1 worktrees are in use or dirty}" "$marker" > "$countfile.result"
    fi
    exit 0 ;;
  capture-pane)
    if [ "${FM_FAKE_SLOW_GET:-0}" = 1 ]; then
      /bin/sleep 1
      printf 'still preparing a checkout\r\n'
      exit 0
    fi
    if [ -n "${FM_FAKE_LOCK:-}" ] && { [ -e "$FM_FAKE_LOCK" ] || [ -L "$FM_FAKE_LOCK" ]; }; then
      : > "$countfile.lock-held"
    fi
    [ ! -f "$countfile.result" ] || cat "$countfile.result"; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" treehouse
  printf '%s\n' "$fakebin"
}

# make_settle_case <name> <id> <stale_reads> builds a home, a primary project
# with a real worktree (the eventual settled path), and a separate real git
# repo standing in for the stale path (a real checkout of something else
# entirely, distinct from both the project and the worktree - mirroring the
# live incident where the stale read was another real firstmate home).
make_settle_case() {
  local name=$1 id=$2 stale_reads=$3 case_dir home proj wt stale fakebin countfile
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  stale="$case_dir/stale-other-checkout"
  countfile="$case_dir/pane-call-count"
  fakebin=$(make_settle_fakebin "$case_dir/fake")
  mkdir -p "$home/data" "$home/projects" "$home/state" "$home/config"
  printf 'codex\n' > "$home/config/crew-harness"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  fm_git_init_commit "$stale"
  mkdir -p "$home/data/$id"
  cat > "$home/data/$id/brief.md" <<EOF
# Task
## Captain's intent
Exercise settled-worktree detection for $id.

## Firstmate spec
Record only the pane's stable worktree.
EOF
  touch "$home/state/.last-watcher-beat"
  printf '%s\n' "$case_dir|$home|$proj|$wt|$stale|$fakebin|$countfile|$stale_reads"
}

read_settle_record() {
  IFS='|' read -r _ HOME_DIR PROJ_DIR WT_DIR STALE_DIR FAKEBIN_DIR COUNTFILE STALE_READS <<EOF
$1
EOF
}

run_settle_spawn() {
  local id=$1
  # The runner already holds real capacity. Give only the fake terminal
  # a fixed load reading so admission cannot mask a pane-path failure.
  printf '1\nmax-load1 4\npressure-file %s\n' "$HOME_DIR/beat.json" > "$HOME_DIR/config/lane-capacity"
  cat > "$HOME_DIR/beat.json" <<'JSON'
{"schema":"lookout.beat","schema_version":"1.0","host":"fixture","interval_s":60,
 "machine":{"pressure":{"level":"ok","why":[]},"load":{"l1":1},"mem":{"avail_gb":8,"total_gb":16},"on_battery":false}}
JSON
  FM_USAGE_PROFILE=off FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" \
    FM_FAKE_PANE_PATH="$WT_DIR" FM_FAKE_PANE_STALE="$STALE_DIR" \
    FM_FAKE_PANE_STALE_READS="$STALE_READS" FM_FAKE_PANE_COUNTFILE="$COUNTFILE" \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$SPAWN" "$id" "$PROJ_DIR" --model codex-test --effort high --mode no-mistakes --yolo off 2>&1
}

# A single stale first read (the exact incident) must not be accepted: the
# loop should keep polling until two consecutive reads agree, landing on the
# real settled worktree instead.
test_single_stale_first_read_is_not_accepted() {
  local rec id out status
  id=settle-single-stale-z1
  rec=$(make_settle_case settle-single "$id" 1)
  read_settle_record "$rec"

  out=$(run_settle_spawn "$id")
  status=$?
  expect_code 0 "$status" "spawn should succeed once the pane settles: $out"
  assert_contains "$out" "spawned $id" "spawn did not report success"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" \
    "meta did not record the settled worktree"
  assert_no_grep "worktree=$STALE_DIR" "$HOME_DIR/state/$id.meta" \
    "meta wrongly recorded the transient stale path as the worktree"
  pass "a single transient stale pane_current_path read is not accepted as the worktree"
}

# A pane that reports the real worktree from the very first read costs exactly
# one confirming read - not a whole extra polling cycle on top of it. Counting
# the pane reads measures the loop itself; wall-clock time would fold in every
# other cost of a spawn (fetch, trust registration) and drift with the machine.
test_already_settled_pane_costs_one_confirm_read() {
  local rec id out status reads
  id=settle-already-settled-z2
  rec=$(make_settle_case settle-already-settled "$id" 0)
  read_settle_record "$rec"

  out=$(run_settle_spawn "$id")
  status=$?
  expect_code 0 "$status" "spawn should succeed when the pane is already settled"$'\n'"$out"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" \
    "meta did not record the already-settled worktree"
  reads=$(cat "$COUNTFILE")
  [ "$reads" -eq 3 ] || fail "already-settled pane took $reads reads to confirm - expected the first read, one confirmation, and the launch-boundary cwd check"
  pass "an already-settled pane confirms on the next read, not a whole extra cycle"
}

# make_primary_case <name> <id> <stale_reads> builds the linked-home shape: the
# spawning project is itself a LINKED worktree of the repository, and the path
# the pane transiently reports is that repository's PRIMARY checkout. `treehouse
# get` reports the repository it is preparing a slot from as its own cwd while
# it is still fetching and checking out, so the pane reads the primary for the
# first seconds. The primary is not the spawning project, so a poll that only
# compares against the project accepts it as the worktree, and the isolation
# guard then refuses the launch even though treehouse went on to enter a real
# slot. The settled path is a second linked worktree of the same repository.
make_primary_case() {
  local name=$1 id=$2 stale_reads=$3 case_dir home primary proj wt fakebin countfile
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  primary="$case_dir/primary"
  proj="$case_dir/mate"
  wt="$case_dir/slot"
  countfile="$case_dir/pane-call-count"
  fakebin=$(make_settle_fakebin "$case_dir/fake")
  fm_test_spawn_home "$home" codex
  fm_git_worktree "$primary" "$proj" "mate-$name"
  git -C "$primary" worktree add --quiet -b "slot-$name" "$wt"
  fm_test_spawn_brief "$home" "$id" "Exercise primary-checkout transient detection for $id."
  printf '%s\n' "$case_dir|$home|$proj|$wt|$primary|$fakebin|$countfile|$stale_reads"
}

# The exact incident: the pane reports the repository primary for the first
# reads, then settles into the slot treehouse actually created. The primary must
# never be adopted as the worktree, so the spawn lands on the settled slot.
test_transient_primary_checkout_is_not_accepted() {
  local rec id out status
  id=settle-primary-transient-z3
  rec=$(make_primary_case settle-primary-transient "$id" 3)
  read_settle_record "$rec"
  fm_test_fake_sleep_noop "$FAKEBIN_DIR"

  out=$(run_settle_spawn "$id")
  status=$?
  expect_code 0 "$status" "spawn should succeed once the pane leaves the primary checkout"$'\n'"$out"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" \
    "meta did not record the settled worktree"
  assert_no_grep "worktree=$STALE_DIR" "$HOME_DIR/state/$id.meta" \
    "meta wrongly recorded the repository primary checkout as the worktree"
  pass "a transient primary-checkout pane read is not accepted as the worktree"
}

# A real large acquisition exceeded the old window while Treehouse and Git
# remained in the terminal's foreground group. Model that same primary-path
# transient beyond 60 polls, then let the copy finish normally.
test_large_acquisition_outlives_the_initial_window() {
  local rec id out status preparing_ps
  id=settle-large-acquisition-z6
  rec=$(make_primary_case settle-large-acquisition "$id" 65)
  read_settle_record "$rec"
  fm_test_fake_sleep_noop "$FAKEBIN_DIR"
  cat > "$FAKEBIN_DIR/ps" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -t ] && [ "${2:-}" = n18-preparing ]; then
  if [ "$(cat "$FM_FAKE_PANE_COUNTFILE")" -le 65 ]; then
    printf '123 123 123 /usr/local/bin/treehouse\n'
  else
    printf '123 123 123 /bin/bash\n'
  fi
  exit 0
fi
exec /bin/ps "$@"
SH
  chmod +x "$FAKEBIN_DIR/ps"
  preparing_ps="$FAKEBIN_DIR/ps"

  out=$(run_settle_spawn "$id")
  status=$?
  expect_code 0 "$status" "a live Treehouse acquisition must outlast the old deadline"$'\n'"$out"
  assert_contains "$out" "waiting for Treehouse to enter the isolated worktree (60 polls)" \
    "slow acquisition did not report progress past the initial window"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" \
    "slow acquisition did not record the completed isolated copy"
  pass "a live Treehouse acquisition can finish beyond 60 polls"

  # The same slow preparation can exit unsuccessfully. Its disappearance must
  # end the extended wait, without accepting the primary or publishing a task.
  id=settle-late-failure-z7
  rec=$(make_primary_case settle-late-failure "$id" 100000)
  read_settle_record "$rec"
  fm_test_fake_sleep_noop "$FAKEBIN_DIR"
  cp "$preparing_ps" "$FAKEBIN_DIR/ps"
  out=$(run_settle_spawn "$id")
  status=$?
  [ "$status" -ne 0 ] || fail "spawn accepted a failed slow acquisition"$'\n'"$out"
  assert_contains "$out" "after 66 polls and no foreground Treehouse was observed" \
    "spawn did not stop when the slow acquisition exited"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "failed slow acquisition published metadata"
  pass "a slow acquisition that exits ends the extended wait without launching"
}

# A pane that never leaves the primary checkout must still fail at the deadline
# rather than waiting forever or recording the primary.
test_primary_checkout_that_never_settles_fails_at_the_deadline() {
  local rec id out status
  id=settle-primary-stuck-z4
  rec=$(make_primary_case settle-primary-stuck "$id" 100000)
  read_settle_record "$rec"
  fm_test_fake_sleep_noop "$FAKEBIN_DIR"

  out=$(run_settle_spawn "$id")
  status=$?
  [ "$status" -ne 0 ] || fail "spawn accepted a pane that never left the primary checkout"$'\n'"$out"
  assert_contains "$out" "did not enter an isolated worktree" \
    "spawn did not explain that the pane never reached an isolated worktree"
  assert_contains "$out" "$STALE_DIR" \
    "the refusal did not name the path the pane kept reporting"
  assert_contains "$out" "repository's primary checkout" \
    "the refusal did not say why that path was rejected"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "refused spawn published task metadata"
  pass "a pane stuck on the primary checkout fails loudly at the deadline"
}

test_unborn_head_project_is_refused_at_once() {
  local rec id out status started elapsed
  id=settle-unborn-head-z5
  rec=$(make_settle_case settle-unborn "$id" 0)
  read_settle_record "$rec"
  PROJ_DIR="$TMP_ROOT/settle-unborn/unborn-project"
  git init -q "$PROJ_DIR"
  fm_git_config_identity "$PROJ_DIR"

  started=$SECONDS
  out=$(run_settle_spawn "$id")
  status=$?
  elapsed=$((SECONDS - started))
  expect_code 1 "$status" "spawn into a project with no commit should be refused"
  assert_contains "$out" "unborn HEAD" "the refusal did not name the unborn HEAD cause"
  assert_contains "$out" "make one commit" "the refusal did not name the remedy"
  [ "$elapsed" -lt 30 ] || fail "refusal took ${elapsed}s instead of failing before the treehouse wait"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "refused spawn published task metadata"
  [ -z "$(git -C "$PROJ_DIR" rev-list --all 2>/dev/null)" ] || fail "spawn committed into the project"
  pass "a project with an unborn HEAD is refused at once with its cause named"
}

test_acquisition_failure_is_reported_immediately() {
  local expected=$1 diagnostic=$2
  local rec id out status reads lock
  id="settle-treehouse-failure-$expected"
  rec=$(make_settle_case "failure-$expected" "$id" 100000)
  read_settle_record "$rec"
  STALE_DIR=$PROJ_DIR
  WT_DIR=$PROJ_DIR
  lock=$(FM_HOME="$HOME_DIR" bash -c '. "$1"; fm_treehouse_project_lock_path "$2"' _ "$ROOT/bin/fm-wake-lib.sh" "$PROJ_DIR")
  fm_test_fake_sleep_noop "$FAKEBIN_DIR"
  out=$(FM_FAKE_TREEHOUSE_FAIL=1 FM_FAKE_TREEHOUSE_ERROR="$diagnostic" FM_FAKE_LOCK="$lock" run_settle_spawn "$id")
  status=$?
  expect_code "$expected" "$status" "unexpected acquisition outcome: $out"
  assert_contains "$out" 'finished with status 23' 'the real acquisition status was lost'
  assert_contains "$out" "$diagnostic" 'the real acquisition output was lost'
  if [ "$expected" = 75 ]; then
    assert_present "$HOME_DIR/state/$id.spawn-deferred" 'the full pool lost the saved launch'
    grep -Eq '^capacity[[:space:]]+capacity[[:space:]]+treehouse-slot-available[[:space:]].*Treehouse pool.*full.*no eligible archive' \
      "$HOME_DIR/state/$id.dispatch-wait" || fail 'the full pool did not record a capacity wait with the cause'
  else
    assert_absent "$HOME_DIR/state/$id.spawn-deferred" 'an unrelated acquisition failure was queued'
    assert_absent "$HOME_DIR/state/$id.dispatch-wait" 'an unrelated acquisition failure became a capacity wait'
  fi
  reads=0
  [ ! -f "$COUNTFILE" ] || reads=$(cat "$COUNTFILE")
  [ "$reads" -lt 10 ] || fail "failure waited for $reads path polls"
  [ ! -e "$COUNTFILE.lock-held" ] || fail 'project lock was held while waiting for Treehouse'
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail 'failed acquisition published metadata'
  pass "a completed acquisition exits $expected without the 60-poll wait"
}

test_bounded_checkout_wait() {
  local rec id out status
  id=settle-time-limit
  rec=$(make_primary_case settle-time-limit "$id" 100000)
  read_settle_record "$rec"
  out=$(FM_SPAWN_TREEHOUSE_WAIT_SECONDS=1 FM_FAKE_SLOW_GET=1 run_settle_spawn "$id")
  status=$?
  expect_code 1 "$status" "a stalled acquisition did not refuse the launch: $out"
  assert_contains "$out" "reached the 1s Treehouse wait limit" "a timed-out task lost its reason"
  assert_contains "$out" "Check the pool before retrying." "missing next step"
  assert_absent "$HOME_DIR/state/$id.meta" "the timed-out launch published an unverified copy"
  assert_absent "$HOME_DIR/state/.task-set.lock" "timeout retained the task-set lock"
  [ ! -s "$COUNTFILE.window" ] || fail "timeout left the newly created endpoint open"
  pass "a stalled Treehouse wait ends without adopting a stale copy or retaining the launch lock"
}

test_bounded_checkout_wait
if [ "${FM_TEST_ONLY:-}" = bounded-checkout ]; then exit 0; fi
test_single_stale_first_read_is_not_accepted
test_already_settled_pane_costs_one_confirm_read
test_transient_primary_checkout_is_not_accepted
test_large_acquisition_outlives_the_initial_window
test_primary_checkout_that_never_settles_fails_at_the_deadline
test_unborn_head_project_is_refused_at_once
test_acquisition_failure_is_reported_immediately 1 'project could not be inspected'
test_acquisition_failure_is_reported_immediately 75 'all 1 worktrees are in use or dirty'

echo "# all fm-spawn-worktree-settle tests passed"
