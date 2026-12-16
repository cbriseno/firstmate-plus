#!/usr/bin/env bash
# Behavior tests for bin/fm-cleanup.sh's disposable temporary sweep: stale
# unheld fm-*, firstmate-* and configured temp roots and their stale direct
# children go without any archive; fresh, held, foreign-device and linked
# worktree material stays; --dry-run deletes nothing. Task roots and task
# data require positive proof even when stale. FM_CLEANUP_NOW moves the clock.
# The watcher starts the sweep itself under disk pressure and wakes the primary
# only when a finished sweep left the disk low.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CLEANUP="$ROOT/bin/fm-cleanup.sh"

# future <path...>: set mtime two days past the real clock, so the path reads
# fresh against FM_CLEANUP_NOW a day and a minute ahead (ctime cannot move).
future() {
  python3 -c 'import os, sys, time
t = time.time() + 2 * 86400
for p in sys.argv[1:]:
    os.utime(p, (t, t), follow_symlinks=False)' "$@"
}

setup_world() {
  WORLD=$(fm_test_tmproot fm-test-cleanup-world)
  HOME_DIR=$WORLD/home TEMPS=$WORLD/temps
  mkdir -p "$HOME_DIR/data" "$HOME_DIR/state" "$HOME_DIR/config" "$TEMPS"
  : > "$HOME_DIR/data/backlog.md"
}

run_cleanup() {  # <--dry-run|--apply>
  HOME=$WORLD FM_HOME=$HOME_DIR FM_CLEANUP_TEMP_ROOTS=$TEMPS \
    FM_CLEANUP_NOW=$(( $(date +%s) + 86400 + 60 )) bash "$CLEANUP" "$1"
}

test_stale_scratch_goes_and_fresh_stays() {
  local out
  setup_world
  mkdir -p "$TEMPS/fm-old/sub" "$TEMPS/firstmate-test-1000-run.x" "$TEMPS/fm-open/old-trial" "$TEMPS/fm-open/new-trial" "$TEMPS/other-tool"
  printf 'x\n' > "$TEMPS/fm-old/sub/file"
  printf 'x\n' > "$TEMPS/fm-open/new-trial/file"
  future "$TEMPS/fm-open/new-trial/file"
  out=$(run_cleanup --apply) || fail "fm-cleanup.sh --apply failed: $out"
  assert_absent "$TEMPS/fm-old" "a stale fm-* root survived"
  assert_absent "$TEMPS/firstmate-test-1000-run.x" "a stale firstmate-* root survived"
  assert_absent "$TEMPS/fm-open/old-trial" "a stale child of a live root survived"
  assert_present "$TEMPS/fm-open/new-trial/file" "a fresh child was deleted"
  assert_present "$TEMPS/other-tool" "a temp root outside the patterns was deleted"
  assert_contains "$out" "apply stale-scratch $TEMPS/fm-old" "the removal was not reported"
  pass "stale disposable scratch goes, fresh and unrelated material stays"
}

# Real incident (8 Dec): a rebase copy from `git clone --local` outlived its
# process for two days, because the project repository kept freshening and
# repacking the pack files the copy shares with it by hard link.
test_shared_hard_links_do_not_keep_scratch_fresh() {
  local out
  setup_world
  mkdir -p "$TEMPS/fm-merge-rebase.x/c/.git/objects/pack" "$WORLD/project/objects/pack"
  printf 'pack\n' > "$WORLD/project/objects/pack/p.pack"
  ln "$WORLD/project/objects/pack/p.pack" "$TEMPS/fm-merge-rebase.x/c/.git/objects/pack/p.pack"
  future "$WORLD/project/objects/pack/p.pack"
  out=$(run_cleanup --apply) || fail "fm-cleanup.sh --apply failed: $out"
  assert_absent "$TEMPS/fm-merge-rebase.x" "a copy stayed fresh through files another repository freshened"
  assert_present "$WORLD/project/objects/pack/p.pack" "the project's own link was removed"

  # When the repository prunes its link, the copy's file keeps an old content
  # time but a new change time.
  local start
  mkdir -p "$TEMPS/fm-merge-rebase.y/c/.git/objects/2d"
  printf 'loose\n' > "$WORLD/project/objects/loose"
  ln "$WORLD/project/objects/loose" "$TEMPS/fm-merge-rebase.y/c/.git/objects/2d/loose"
  start=$(date +%s)
  sleep 3
  rm "$WORLD/project/objects/loose"
  out=$(HOME=$WORLD FM_HOME=$HOME_DIR FM_CLEANUP_TEMP_ROOTS=$TEMPS FM_CLEANUP_NOW=$((start + 86400 + 2)) \
    bash "$CLEANUP" --apply) || fail "fm-cleanup.sh --apply failed: $out"
  assert_absent "$TEMPS/fm-merge-rebase.y" "a copy stayed fresh because another repository pruned a file it shared"
  pass "files shared by hard link with another path do not keep a stale scratch root fresh"
}

test_dry_run_deletes_nothing() {
  local out
  setup_world
  mkdir -p "$TEMPS/fm-old"
  out=$(run_cleanup --dry-run) || fail "fm-cleanup.sh --dry-run failed: $out"
  assert_present "$TEMPS/fm-old" "--dry-run deleted a stale root"
  assert_contains "$out" "safe stale-scratch $TEMPS/fm-old" "--dry-run did not list the candidate"
  pass "--dry-run lists candidates and deletes nothing"
}

test_configured_patterns_are_swept() {
  setup_world
  printf 'puppeteer_dev_chrome_profile-*  # browser test profiles\n*\n' > "$HOME_DIR/config/cleanup-temp-patterns"
  mkdir -p "$TEMPS/puppeteer_dev_chrome_profile-ab12" "$TEMPS/keep-me"
  run_cleanup --apply >/dev/null || fail "fm-cleanup.sh --apply failed"
  assert_absent "$TEMPS/puppeteer_dev_chrome_profile-ab12" "a configured stale pattern survived"
  assert_present "$TEMPS/keep-me" "a bare * pattern was honored"
  pass "config/cleanup-temp-patterns extends the sweep and ignores a bare wildcard"
}

test_held_and_linked_material_stays() {
  local pid
  setup_world
  mkdir -p "$TEMPS/fm-held" "$TEMPS/fm-linked" "$WORLD/repo-gitdir"
  printf 'gitdir: %s\n' "$WORLD/repo-gitdir" > "$TEMPS/fm-linked/.git"
  (cd "$TEMPS/fm-held" && exec sleep 60) &
  pid=$!
  run_cleanup --apply >/dev/null || { kill "$pid" 2>/dev/null; fail "fm-cleanup.sh --apply failed"; }
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  assert_present "$TEMPS/fm-held" "a root a process works in was deleted"
  assert_present "$TEMPS/fm-linked/.git" "a linked worktree of an outside repository was deleted"
  pass "held roots and linked worktrees stay"
}

test_closed_and_unowned_task_scratch_stays_without_recovery() {
  local out
  setup_world
  mkdir -p "$HOME_DIR/data/done-task/.cache" "$TEMPS/fm-done-task" "$TEMPS/fm-orphan/gotmp"
  printf '{"valid": true, "id": "done-task"}\n' > "$HOME_DIR/data/done-task/completion.json"
  printf 'unique\n' > "$TEMPS/fm-done-task/file"
  printf 'unique cache\n' > "$HOME_DIR/data/done-task/.cache/notes"
  printf 'orphan\n' > "$TEMPS/fm-orphan/notes"
  out=$(run_cleanup --dry-run) || fail "fm-cleanup.sh --dry-run failed"
  assert_contains "$out" "retain task-recovery-required $TEMPS/fm-done-task" "the closed task root was not protected"
  assert_contains "$out" "reclaimable_kib 0" "unproven task scratch was offered"
  run_cleanup --apply >/dev/null || fail "fm-cleanup.sh --apply failed"
  assert_present "$TEMPS/fm-done-task/file" "closing the task made unique scratch disposable"
  assert_present "$HOME_DIR/data/done-task/.cache/notes" "a directory name made unique task data disposable"
  assert_present "$TEMPS/fm-orphan/notes" "a native root without an owner was swept by age"
  pass "closed and unowned task scratch stays until recovery and ownership are proven"
}

test_task_work_root_stays_without_recovery() {
  setup_world
  mkdir -p "$HOME_DIR/data/done-task/work/lab" "$HOME_DIR/data/open-task/work/lab"
  printf '{"valid": true, "id": "done-task"}\n' > "$HOME_DIR/data/done-task/completion.json"
  printf 'report\n' > "$HOME_DIR/data/done-task/report.md"
  run_cleanup --apply >/dev/null || fail "fm-cleanup.sh --apply failed"
  assert_present "$HOME_DIR/data/done-task/work/lab" "a closed task's unproven work was deleted"
  assert_present "$HOME_DIR/data/done-task/report.md" "a closed task's report was deleted"
  assert_present "$HOME_DIR/data/open-task/work/lab" "an open task's persistent work was deleted"
  pass "a task's persistent work root stays while open or unproven"
}

test_task_history_retention() {
  local adapter=$1 backend=$2 out task historical copy held_copy project unique linked backup redundant head
  setup_world
  fm_test_tasks_toml "$HOME_DIR/.tasks.toml"
  printf '%s\n' "$backend" > "$HOME_DIR/config/backlog-backend"
  cat > "$HOME_DIR/data/backlog.md" <<'EOF'
# Backlog

## In flight

- [ ] active - Active task

## Queued

- [ ] reopened - Reopened task

## Done

- [x] historical - Finished before receipts (done 2026-11-12)
- [x] still-owned - Closed row with live metadata
- [x] unique-work - Work is a repository with a private commit
- [x] linked-work - Work contains a linked checkout
- [x] backup-work - Work contains a backup with changes
EOF
  cat > "$HOME_DIR/data/done-archive.md" <<'EOF'
# Done archive

- [x] retired - Archived after closure (done 2026-10-12)
- [x] reopened - Closed before reopening (done 2026-10-12)
EOF
  for task in historical retired reopened active still-owned unknown; do
    mkdir -p "$HOME_DIR/data/$task/work/copy"
  done
  historical="$HOME_DIR/data/historical"
  copy="$historical/old-home"
  held_copy="$historical/home-with-repo"
  for task in "$copy" "$held_copy"; do
    mkdir -p "$task/config" "$task/state" "$task/data"
    touch "$task/data/backlog.md" "$task/data/captain.md"
  done
  mkdir -p "$held_copy/projects"
  git init -q "$held_copy/projects/local" || fail "could not create a project repository"
  project="$HOME_DIR/projects/source"
  fm_git_init_commit "$project" || fail "could not create the source repository"
  git -C "$project" remote add origin "$project" || fail "could not set the fixture origin"
  unique="$HOME_DIR/data/unique-work/work"
  git clone -q "$project" "$unique" || fail "could not create the work clone"
  fm_git_config_identity "$unique" || fail "could not configure the work clone"
  printf 'unique\n' > "$unique/private.txt"
  git -C "$unique" add private.txt || fail "could not stage the private file"
  git -C "$unique" commit -qm private || fail "could not create a private commit in the work clone"
  head=$(git -C "$unique" rev-parse HEAD) || fail "could not read the private commit"
  if git -C "$project" cat-file -e "$head" 2>/dev/null; then
    fail "the fixture source already contains the private commit"
  fi
  linked="$HOME_DIR/data/linked-work/work/lab/checkout"
  backup="$HOME_DIR/data/backup-work/work/.cache/worktree-backup.fixture"
  redundant="$HOME_DIR/data/backup-work/work/redundant"
  mkdir -p "$linked" "$backup"
  printf 'gitdir: %s\n' "$project/.git" > "$linked/.git"
  printf 'saved changes\n' > "$backup/changes.patch"
  git clone -q "$project" "$redundant" || fail "could not create a redundant clone"
  mkdir -p "$historical/worktree-backup.fixture" "$historical/.cache" "$historical/profile/Default"
  touch "$historical/worktree-backup.fixture/changes.patch"
  touch "$historical/profile/Local State" "$historical/profile/Default/Preferences"
  printf 'report\n' > "$historical/report.md"
  printf 'log\n' > "$historical/validation.log"
  printf 'capture\n' > "$historical/witness.png"
  printf '{"valid": true, "id": "reopened"}\n' > "$HOME_DIR/data/reopened/completion.json"
  touch "$HOME_DIR/state/still-owned.meta"
  if [ "$adapter" = Darwin ]; then
    mkdir "$WORLD/shims"
    cat > "$WORLD/shims/sitecustomize.py" <<'PY'
import os
import platform

platform.system = lambda: "Darwin"
isdir = os.path.isdir
os.path.isdir = lambda path: path != "/proc/self/fd" and isdir(path)
PY
    cat > "$WORLD/shims/lsof" <<'SH'
#!/usr/bin/env bash
touch "$HOME/lsof.called"
SH
    chmod +x "$WORLD/shims/lsof"
    export PYTHONPATH="$WORLD/shims" PATH="$WORLD/shims:$PATH"
  fi
  for task in historical retired reopened active still-owned unknown unique-work; do
    mkdir -p "$HOME_DIR/state/primary-actions/$task"
    printf 'settled\n' > "$HOME_DIR/state/primary-actions/$task/.settled-old-check"
  done
  printf 'open\n' > "$HOME_DIR/state/primary-actions/unique-work/integrate-delivery"
  out=$(run_cleanup --dry-run) || fail "history dry run failed: $out"
  assert_contains "$out" "safe closed-task-primary-actions $HOME_DIR/state/primary-actions/historical" \
    "a closed task's settled primary actions were not reported"
  assert_present "$HOME_DIR/state/primary-actions/historical/.settled-old-check" "dry run removed settled primary actions"
  assert_contains "$out" "retain unregistered-task-data $HOME_DIR/data/historical/work" "historical work was not protected"
  assert_contains "$out" "retain unregistered-task-data $HOME_DIR/data/retired/work" "archived work was not protected"
  assert_contains "$out" "retain unknown-task $HOME_DIR/data/unknown" "unknown folder was not reported"
  assert_contains "$out" "retain unregistered-task-data $copy" "unproven home copy was not protected"
  assert_present "$HOME_DIR/data/historical/work/copy" "dry run removed a historical copy"
  out=$(run_cleanup --apply) || fail "could not clean historical tasks: $out"
  assert_present "$HOME_DIR/data/historical/work/copy" "historical copy was removed"
  assert_present "$HOME_DIR/data/retired/work/copy" "archived copy was removed"
  assert_present "$copy/data/captain.md" "an unproven home copy was removed"
  assert_present "$historical/.cache" "an unproven cache was removed"
  assert_present "$historical/profile" "a historical browser profile was removed"
  assert_present "$held_copy/projects/local/.git" "a copied home with an unproven repository was removed"
  assert_present "$historical/worktree-backup.fixture/changes.patch" "an unproven backup was removed"
  assert_present "$unique/private.txt" "historical work lost the clone with a private commit"
  [ "$(git -C "$unique" rev-parse HEAD)" = "$head" ] || fail "historical work lost the private commit"
  assert_present "$linked/.git" "historical work lost the linked checkout"
  assert_present "$backup/changes.patch" "historical work lost a protected backup inside a cache"
  assert_absent "$redundant" "a redundant clone beside protected work survived"
  for task in reopened active still-owned unknown; do
    assert_present "$HOME_DIR/data/$task/work/copy" "$task lost its work copy"
    assert_present "$HOME_DIR/state/primary-actions/$task/.settled-old-check" "$task lost its primary-action receipts"
  done
  for task in historical retired; do
    assert_absent "$HOME_DIR/state/primary-actions/$task" "closed task $task kept its settled primary actions"
  done
  assert_present "$HOME_DIR/state/primary-actions/unique-work/integrate-delivery" "a closed task lost an open primary action"
  for task in report.md validation.log witness.png; do
    assert_present "$historical/$task" "historical evidence $task was removed"
  done
  if [ "$adapter" = Darwin ]; then
    assert_present "$WORLD/lsof.called" "Darwin process listing was not exercised"
  fi
  pass "$adapter cleanup ($backend) uses task history and preserves evidence, custody and active work"
}

test_repository_relationships() {
  local project module work common linked linked_head ordinary unreadable super member module_head shim out
  setup_world
  printf 'manual\n' > "$HOME_DIR/config/backlog-backend"
  printf '# Backlog\n\n## Done\n\n- [x] related - Finished before receipts\n' > "$HOME_DIR/data/backlog.md"
  project="$HOME_DIR/projects/source"
  module="$WORLD/module"
  fm_git_init_commit "$project" || fail "could not create the source repository"
  fm_git_init_commit "$module" || fail "could not create the submodule source"
  git -C "$project" remote add origin "$project" || fail "could not set the fixture origin"
  git -C "$project" -c protocol.file.allow=always submodule add -q "$module" deps/module ||
    fail "could not add the fixture submodule"
  git -C "$project" commit -qm submodule || fail "could not commit the submodule pointer"

  work="$HOME_DIR/data/related/work"
  common="$work/linked source"
  linked="$WORLD/external checkout"
  ordinary="$work/ordinary clone"
  unreadable="$work/unverifiable clone"
  super="$work/superproject"
  for member in "$common" "$ordinary" "$unreadable"; do
    git clone -q "$project" "$member" || fail "could not create the fixture clone"
  done
  git -C "$common" worktree add -q --detach "$linked" HEAD || fail "could not register the external worktree"
  fm_git_config_identity "$linked" || fail "could not configure the linked checkout"
  git -C "$linked" commit --allow-empty -qm detached || fail "could not commit in the linked checkout"
  linked_head=$(git -C "$linked" rev-parse HEAD) || fail "could not read the detached HEAD"
  [ -z "$(git -C "$common" status --porcelain --untracked-files=all --ignored)" ] ||
    fail "the clone holding the external checkout is dirty"

  git -c protocol.file.allow=always clone -q --recurse-submodules "$project" "$super" ||
    fail "could not clone the fixture superproject"
  member="$super/deps/module"
  fm_git_config_identity "$member" || fail "could not configure the submodule"
  git -C "$member" checkout -qb local-module || fail "could not create the local submodule branch"
  git -C "$member" commit --allow-empty -qm local || fail "could not commit to the submodule branch"
  module_head=$(git -C "$member" rev-parse HEAD) || fail "could not read the local submodule commit"
  git -C "$member" checkout -q --detach HEAD^ || fail "could not restore the recorded submodule checkout"
  [ -z "$(git -C "$super" status --porcelain --untracked-files=all --ignored)" ] ||
    fail "the fixture superproject is dirty"

  shim="$WORLD/refused-query"
  mkdir "$shim"
  cat > "$shim/git" <<'SH'
#!/usr/bin/env bash
if [ "$#" -ge 4 ] && [ "$1" = -C ] && [ "$2" = "$CLEANUP_UNVERIFIABLE" ] &&
   [ "$3" = worktree ] && [ "$4" = list ]; then
  touch "$HOME/worktree-query-refused"
  exit 1
fi
exec "$CLEANUP_REAL_GIT" "$@"
SH
  chmod +x "$shim/git"
  out=$(CLEANUP_REAL_GIT="$(command -v git)" CLEANUP_UNVERIFIABLE="$unreadable" PATH="$shim:$PATH" run_cleanup --apply) ||
    fail "could not run fixture cleanup: $out"
  assert_not_contains "$out" "apply clone-refs-in-source $common" "the clone hosting an external worktree was removed"
  assert_not_contains "$out" "apply clone-refs-in-source $super" "the superproject lost its submodule storage"
  assert_present "$WORLD/worktree-query-refused" "cleanup never attempted to verify the worktree list"
  assert_present "$unreadable/.git" "the clone with an unverifiable worktree list was removed"
  assert_present "$common/.git" "the linked checkout lost its common directory"
  assert_present "$linked/.git" "the external checkout was removed"
  [ "$(git -C "$linked" rev-parse HEAD)" = "$linked_head" ] || fail "the detached HEAD was lost"
  [ "$(git -C "$member" rev-parse refs/heads/local-module)" = "$module_head" ] ||
    fail "the local submodule branch was lost"
  assert_absent "$ordinary" "the ordinary clone with integrated refs survived"
  pass "clone cleanup preserves linked worktrees, unverifiable relationships and submodule commits"
}

watcher() {  # <seconds>: exec one bounded watcher over the fixture home
  HOME=$WORLD FM_HOME=$HOME_DIR FM_STATE_OVERRIDE=$HOME_DIR/state FM_CONFIG_OVERRIDE=$HOME_DIR/config \
    FM_DATA_OVERRIDE=$HOME_DIR/data FM_CLEANUP_TEMP_ROOTS=$TEMPS FM_CLEANUP_AUTO=1 \
    FM_CLEANUP_STALE_HOURS=0.0001 FM_SIGNAL_GRACE=1 FM_POLL=1 FM_HEARTBEAT=999999 \
    exec timeout "$1" bash "$ROOT/bin/fm-watch.sh" >/dev/null 2>&1
}

test_watcher_sweeps_and_wakes_while_disk_stays_low() {
  local i pid
  setup_world
  fm_test_track_watcher_state "$HOME_DIR/state"
  printf 'min-disk-gb 100000\n' > "$HOME_DIR/config/lane-capacity"
  mkdir -p "$TEMPS/fm-old"
  # The first watcher starts the detached sweep, which outlives it.
  (watcher 300) &
  pid=$!
  for i in $(seq 1 3000); do
    grep -q '^removed_kib' "$HOME_DIR/state/cleanup-last.log" 2>/dev/null && break
    kill -0 "$pid" 2>/dev/null || [ -e "$HOME_DIR/state/.cleanup-run" ] || break
    sleep 0.1
  done
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  assert_absent "$TEMPS/fm-old" "the watcher did not sweep stale scratch under disk pressure"
  : > "$HOME_DIR/state/.wake-queue"; rm -f "$HOME_DIR/state/.watcher-down"
  (watcher 300)
  grep -q 'disk still low after automatic cleanup' "$HOME_DIR/state/.wake-queue" \
    || fail "a finished sweep that left the disk low did not wake the primary"
  pass "the watcher sweeps under disk pressure and wakes while the disk stays low"
}

test_lab_refuses_external_destinations() {
  local outside out destination
  setup_world
  outside=$TEMPS
  HOME_DIR="$WORLD/lab"
  bash "$ROOT/bin/fm-lab-home.sh" create "$HOME_DIR" >/dev/null || fail "could not create marked lab"
  mkdir -p "$outside/fm-witness"
  printf 'untouched\n' > "$outside/fm-witness/proof"
  if out=$(FM_HOME="$HOME_DIR" FM_CLEANUP_TEMP_ROOTS="$outside" \
    FM_CLEANUP_STALE_HOURS=0 bash "$CLEANUP" --apply 2>&1); then
    fail "cleanup accepted a temporary root outside the lab"
  fi
  assert_contains "$out" 'lab isolation: FM_CLEANUP_TEMP_ROOTS' "wrong reason for rejecting external temps"
  assert_absent "$HOME_DIR/state/.cleanup.lock" "cleanup opened its lock before validation"
  ln -s "$outside" "$HOME_DIR/tmp-link"
  if out=$(FM_HOME="$HOME_DIR" FM_CLEANUP_TEMP_ROOTS="$HOME_DIR/tmp-link" bash "$CLEANUP" --dry-run 2>&1); then
    fail "cleanup accepted a symlink to a temporary root outside the lab"
  fi
  if out=$(FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$outside/must-not-create" \
    bash "$ROOT/bin/fm-watch.sh" --refresh-usage 2>&1); then
    fail "watcher accepted state outside the lab"
  fi
  assert_contains "$out" 'lab isolation: FM_STATE_OVERRIDE' "wrong reason for rejecting external state"
  assert_absent "$outside/must-not-create" "watcher initialized external state before validation"
  for destination in FM_WAKE_QUEUE FM_DIAGNOSTICS_HOME FM_PROCEVENT_CLAIM_ROOT \
      FM_REMOTE_JOB_STATE_ROOT FM_NOTIFICATION_COMMAND_FILE; do
    if out=$(env FM_HOME="$HOME_DIR" "$destination=$outside/fm-witness/proof" \
      bash "$ROOT/bin/fm-watch.sh" --refresh-usage 2>&1); then
      fail "watcher accepted $destination outside the lab"
    fi
    assert_contains "$out" "lab isolation: $destination" "wrong reason for rejecting $destination"
  done
  if out=$(FM_HOME="$HOME_DIR" FM_ROOT_OVERRIDE="$outside" bash "$ROOT/bin/fm-watch.sh" --refresh-usage 2>&1); then
    fail "watcher accepted a root outside the lab"
  fi
  assert_contains "$out" 'lab isolation: FM_ROOT_OVERRIDE' "wrong reason for rejecting an external root"
  out=$(FM_HOME="$HOME_DIR" FM_ROOT_OVERRIDE="$HOME_DIR" bash "$ROOT/bin/fm-watch.sh" --refresh-usage 2>&1) || :
  case "$out" in *'lab isolation'*) fail "watcher refused the lab home as its root: $out" ;; esac
  [ "$(cat "$outside/fm-witness/proof")" = untouched ] || fail "external temporary witness was changed"
  pass "lab maintenance rejects external state, root, wake, diagnostics, claim, notification and cleanup paths before use and accepts the lab home as root"
}

# Real incident (9 Dec): a marked lab's watcher stop and cleaner refused the
# lab's own queue lock while a native writer held it, because the held entry is
# a link to its private owner directory rather than the stock path itself.
hold_lab_wake_lock() {  # <fm-home> <tag>: hold the native queue lock until released
  rm -f -- "$WORLD/$2.held"
  mkfifo "$WORLD/$2.release"
  (FM_HOME=$1 exec bash -c '. "$1/bin/fm-wake-lib.sh"
    fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || exit 1
    : > "$2"; read -r _ < "$3"; fm_lock_release "$FM_WAKE_QUEUE_LOCK"' _ \
    "$ROOT" "$WORLD/$2.held" "$WORLD/$2.release") &
  HOLDER=$!
  for _ in $(seq 1 100); do [ -e "$WORLD/$2.held" ] && return 0; sleep 0.1; done
  fail "the native holder $2 did not acquire the lab queue lock"
}

release_lab_wake_lock() {  # <tag>
  printf 'release\n' > "$WORLD/$1.release"
  wait "$HOLDER" || fail "the native holder $1 did not release cleanly"
  rm -f -- "$WORLD/$1.release" "$WORLD/$1.held"
}

lab_maintenance() {  # <fm-home> <entry point...>: run with stock lab paths only
  env -u STATE -u CONFIG -u DATA -u PROJECTS -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE \
    -u FM_DATA_OVERRIDE -u FM_PROJECTS_OVERRIDE -u FM_ROOT_OVERRIDE -u FM_WAKE_QUEUE \
    -u FM_WAKE_QUEUE_LOCK -u FM_CLEANUP_TEMP_ROOTS FM_HOME="$1" "${@:2}" 2>&1
}

test_lab_accepts_its_own_held_wake_lock() {
  local lock state owner successor out entry home
  setup_world
  HOME_DIR="$WORLD/lab"
  bash "$ROOT/bin/fm-lab-home.sh" create "$HOME_DIR" >/dev/null || fail "could not create marked lab"
  fm_test_track_watcher_state "$HOME_DIR/state"
  # Reach the lab through a linked ancestor too, as macOS reaches /var as /private/var.
  ln -s "$WORLD" "$WORLD/alias"
  state=$(cd -P "$HOME_DIR/state" && pwd -P)
  lock="$HOME_DIR/state/.wake-queue.lock"
  hold_lab_wake_lock "$WORLD/alias/lab" first
  owner=$(readlink "$lock")
  case "$owner" in "$state/.wake-queue.lock.owner."??????*) ;; *) fail "unexpected native owner layout: $owner" ;; esac
  for home in "$HOME_DIR" "$WORLD/alias/lab"; do
    out=$(lab_maintenance "$home" bash "$ROOT/bin/fm-watch-arm.sh" --stop) ||
      fail "watcher stop refused the lab's own held queue lock: $out"
    out=$(lab_maintenance "$home" bash "$CLEANUP" --dry-run) ||
      fail "cleanup refused the lab's own held queue lock: $out"
  done
  [ "$(readlink "$lock")" = "$owner" ] || fail "maintenance changed the held queue lock"
  kill -0 "$HOLDER" || fail "maintenance ended the native holder"
  out=$(FM_HOME=$HOME_DIR bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_acquire_wait_bounded "$FM_WAKE_QUEUE_LOCK" 1' _ "$ROOT"
  ) && fail "a competing native acquirer took the held queue lock"
  [ "$(readlink "$lock")" = "$owner" ] || fail "a competing acquirer replaced the live owner"
  release_lab_wake_lock first
  assert_absent "$lock" "the native release left the queue lock behind"
  hold_lab_wake_lock "$HOME_DIR" second
  successor=$(readlink "$lock")
  [ "$successor" != "$owner" ] || fail "the successor reused its predecessor's owner"
  out=$(lab_maintenance "$HOME_DIR" bash "$CLEANUP" --dry-run) || fail "cleanup refused a successor lock: $out"
  # A record replaced between the snapshot's reads is never accepted on the old evidence.
  out=$(python3 - "$ROOT/bin/fm-lab-paths.py" "$lock" "$owner" <<'PY'
import importlib.util, os, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location("lab_paths", sys.argv[1])
lab = importlib.util.module_from_spec(spec); spec.loader.exec_module(lab)
entry, other = Path(sys.argv[2]), sys.argv[3]
os.mkdir(other, 0o700)
Path(other, "pid").write_text("1\n")
real = lab.read_pid_record
def swap(path, expected):
    record = real(path, expected)
    os.replace(entry, entry.with_name("held"))
    os.symlink(other, entry)
    return record
lab.read_pid_record = swap
print(lab.held_lock_snapshot(entry))
os.remove(entry); os.replace(entry.with_name("held"), entry)
os.remove(Path(other, "pid")); os.rmdir(other)
PY
  ) || fail "the replacement probe failed: $out"
  [ "$out" = None ] || fail "a replaced queue lock passed on its predecessor's evidence: $out"
  [ "$(readlink "$lock")" = "$successor" ] || fail "the replacement probe did not restore the successor"
  release_lab_wake_lock second

  # Every other layout at the stock entry still fails closed.
  mkdir -p "$TEMPS/ext.owner.ABCDEF" "$WORLD/lab-x/state/.wake-queue.lock.owner.ABCDEF"
  printf '1\n' > "$TEMPS/ext.owner.ABCDEF/pid"
  printf '1\n' > "$WORLD/lab-x/state/.wake-queue.lock.owner.ABCDEF/pid"
  owner="$state/.wake-queue.lock.owner.ABCDEF"
  for entry in external sibling-prefix relative alias dotdot dangling short-suffix reaped \
      owner-link shared-mode pid-missing pid-garbage pid-link pid-fifo; do
    rm -rf -- "$lock" "$owner" "$state/real-owner"
    mkdir -m 700 "$owner"; printf '1\n' > "$owner/pid"
    case "$entry" in
      external) ln -s "$TEMPS/ext.owner.ABCDEF" "$lock" ;;
      sibling-prefix) ln -s "$WORLD/lab-x/state/.wake-queue.lock.owner.ABCDEF" "$lock" ;;
      relative) ln -s ".wake-queue.lock.owner.ABCDEF" "$lock" ;;
      alias) ln -s "$WORLD/alias/lab/state/.wake-queue.lock.owner.ABCDEF" "$lock" ;;
      dotdot) ln -s "$state/../state/.wake-queue.lock.owner.ABCDEF" "$lock" ;;
      dangling) ln -s "$owner.reaped.1" "$lock" ;;
      short-suffix) mv "$owner" "$state/.wake-queue.lock.owner.AB"; ln -s "$state/.wake-queue.lock.owner.AB" "$lock" ;;
      reaped) mv "$owner" "$owner.reaped.1"; ln -s "$owner.reaped.1" "$lock" ;;
      owner-link) mv "$owner" "$state/real-owner"; ln -s "$state/real-owner" "$owner"; ln -s "$owner" "$lock" ;;
      shared-mode) chmod 770 "$owner"; ln -s "$owner" "$lock" ;;
      pid-missing) rm "$owner/pid"; ln -s "$owner" "$lock" ;;
      pid-garbage) printf 'x1\n' > "$owner/pid"; ln -s "$owner" "$lock" ;;
      pid-link) rm "$owner/pid"; printf '1\n' > "$state/pid-target"; ln -s "$state/pid-target" "$owner/pid"; ln -s "$owner" "$lock" ;;
      pid-fifo) rm "$owner/pid"; mkfifo "$owner/pid"; ln -s "$owner" "$lock" ;;
    esac
    if out=$(lab_maintenance "$HOME_DIR" bash "$CLEANUP" --dry-run); then
      fail "cleanup accepted a $entry queue lock record"
    fi
    assert_contains "$out" 'lab isolation: state/.wake-queue.lock' "wrong reason for rejecting a $entry queue lock"
    rm -rf -- "$lock" "$owner" "$owner.reaped.1" "$state/real-owner" "$state/.wake-queue.lock.owner.AB" "$state/pid-target"
  done
  # A stable stale record stays for the native reclaimer: the preflight neither refuses nor removes it.
  mkdir -m 700 "$owner"; printf '999999999\n' > "$owner/pid"; ln -s "$owner" "$lock"
  out=$(lab_maintenance "$HOME_DIR" bash "$CLEANUP" --dry-run) || fail "cleanup refused a stale native record: $out"
  [ "$(readlink "$lock")" = "$owner" ] || fail "the preflight relinked a stale native record"
  [ -f "$owner/pid" ] || fail "the preflight removed a stale native record"
  rm -rf -- "$lock" "$owner"
  pass "lab maintenance accepts its own held, successor and stale queue lock records and refuses every other layout"
}

test_lab_watcher_cleans_its_own_temps() {
  local outside pid i
  setup_world
  outside=$TEMPS
  HOME_DIR="$WORLD/lab"
  bash "$ROOT/bin/fm-lab-home.sh" create "$HOME_DIR" >/dev/null || fail "could not create marked lab"
  fm_test_track_watcher_state "$HOME_DIR/state"
  mkdir -p "$HOME_DIR/tmp/fm-local" "$outside/fm-shared"
  printf 'untouched\n' > "$outside/fm-shared/proof"
  : > "$HOME_DIR/data/backlog.md"
  printf 'min-disk-gb 100000\n' > "$HOME_DIR/config/lane-capacity"
  (TMPDIR="$outside" FM_CLEANUP_TEMP_ROOTS='' FM_HOME="$HOME_DIR" FM_CLEANUP_AUTO=1 \
    FM_CLEANUP_STALE_HOURS=0 FM_POLL=1 FM_BUDGETS=0 \
    exec bash "$ROOT/bin/fm-watch.sh") >"$WORLD/lab-watch.log" 2>&1 &
  pid=$!
  for i in $(seq 1 300); do
    grep -q '^removed_kib' "$HOME_DIR/state/cleanup-last.log" 2>/dev/null && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  grep -q '^removed_kib' "$HOME_DIR/state/cleanup-last.log" ||
    fail "lab cleaning did not complete: $(cat "$WORLD/lab-watch.log")"
  assert_absent "$HOME_DIR/tmp/fm-local" "the watcher's lab scratch survived"
  [ "$(cat "$outside/fm-shared/proof")" = untouched ] || fail "shared temporary witness was changed"
  pass "a lab watcher cleans private scratch even with a shared ambient TMPDIR"
}

test_history_adapters() {
  (test_task_history_retention "$(uname -s)" manual) || exit
  if command -v tasks-axi >/dev/null 2>&1; then
    (test_task_history_retention "$(uname -s)" tasks-axi) || exit
  fi
  if [ "$(uname -s)" != Darwin ]; then
    (test_task_history_retention Darwin manual) || exit
  fi
}

if [ "${FM_CLEANUP_TEST_PART:-}" = history ]; then
  test_history_adapters
  test_repository_relationships
  exit
fi
test_storage_inventory() (
  local output result file
  setup_world
  export FM_DIAGNOSTICS_HOME="$WORLD/diag" FM_DIAGNOSTICS=1
  export FM_DU_REAL FM_DU_RECORD="$WORLD/invocations"
  FM_DU_REAL=$(command -v du)
  mkdir -p "$WORLD/bin" "$WORLD/.treehouse" "$TEMPS/fm-stale" "$HOME_DIR/.git"
  cat > "$WORLD/bin/du" <<'SH'
#!/usr/bin/env bash
printf 'call\n' >> "$FM_DU_RECORD"
if [ "${FM_DU_FAIL:-0}" = 1 ]; then printf '0\t/\n'; exit 1; fi
exec "$FM_DU_REAL" "$@"
SH
  chmod +x "$WORLD/bin/du"
  export PATH="$WORLD/bin:$PATH"
  python3 -IB - "$HOME_DIR/data" <<'PY'
import os, sys
from pathlib import Path
root = Path(sys.argv[1])
for i in range(96):
    (root / ("private folder " + str(i))).mkdir()
file = root / "private folder 0/private-name"
file.write_bytes(b"a" * 65536)
os.link(file, root / "private folder 1/shared")
PY
  output=$(run_cleanup --inventory) || fail "inventory failed: $output"
  assert_contains "$output" 'inventory_kib data ' 'task storage was not measured'
  assert_not_contains "$output" 'private folder' 'inventory printed a task path'
  [ "$(wc -l < "$FM_DU_RECORD")" -eq 4 ] || fail 'directory probes scaled with task count'
  file="$HOME_DIR/data/private folder 3/growth"
  python3 -IB -c 'import sys; open(sys.argv[1], "wb").write(b"x" * 131072)' "$file"
  run_cleanup --inventory >/dev/null || fail 'second inventory failed'
  assert_present "$TEMPS/fm-stale" 'inventory removed stale work'
  assert_present "$file" 'inventory removed task evidence'
  if FM_DU_FAIL=1 run_cleanup --inventory >/dev/null; then fail 'partial measurement succeeded'; fi
  result=$(bash "$ROOT/bin/fm-diag.sh" report --json) || fail 'inventory report failed'
  jq -e '(.storage|length)==4 and all(.storage[]; .samples==2)
    and any(.storage[]; .area=="data" and .change_kib>0 and .roots==96)
    and .timings["inventory.data"].count==2' <<< "$result" >/dev/null || fail 'growth, timing or sample count lost'
  if grep -Eq 'private folder|private-name|fm-stale' "$FM_DIAGNOSTICS_HOME/firstmate/events.jsonl"; then
    fail 'inventory exposed a path'
  fi
  FM_DIAGNOSTICS=0 run_cleanup --inventory >/dev/null || fail 'disabled diagnostics blocked inventory'
  [ "$(wc -l < "$FM_DIAGNOSTICS_HOME/firstmate/events.jsonl")" -eq 8 ] || fail 'disabled or failed scan wrote sizes'
  pass 'one task tree scan records per-area growth without publishing names or removing work'
)

case "${FM_TEST_ONLY:-}" in
  storage-inventory) test_storage_inventory; exit $? ;;
  storage-reclaim)
    test_stale_scratch_goes_and_fresh_stays
    test_shared_hard_links_do_not_keep_scratch_fresh
    test_dry_run_deletes_nothing
    test_held_and_linked_material_stays
    exit $? ;;
esac
test_storage_inventory
test_stale_scratch_goes_and_fresh_stays
test_shared_hard_links_do_not_keep_scratch_fresh
test_dry_run_deletes_nothing
test_configured_patterns_are_swept
test_held_and_linked_material_stays
test_closed_and_unowned_task_scratch_stays_without_recovery
test_task_work_root_stays_without_recovery
test_history_adapters
test_repository_relationships
test_watcher_sweeps_and_wakes_while_disk_stays_low
test_lab_refuses_external_destinations
test_lab_accepts_its_own_held_wake_lock
test_lab_watcher_cleans_its_own_temps
