#!/usr/bin/env bash
# Behavior tests for fm-spawn.sh batch dispatch (`id=repo` pairs).
#
# These exercise argument routing only: each spawn attempt fails fast at the
# missing-brief check, which is reached before any tmux/treehouse side effect, so
# the tests create no windows or worktrees. FM_SPAWN_NO_GUARD=1 keeps them off the
# live watcher guard / state. Parser and path-scoping cases are table-driven; the
# only behavior asserted on its own is "a multi-pair batch does not stop after the
# first failure".
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-batch)
mkdir -p "$TMP_ROOT/batch-home"
export FM_BACKEND=tmux

# Keep batch attempts in an empty fixture home, including invocations that
# refuse their arguments before reaching the missing-brief check.
run_spawn() {
  FM_ROOT_OVERRIDE='' \
    FM_HOME="$TMP_ROOT/batch-home" \
    FM_STATE_OVERRIDE='' \
    FM_DATA_OVERRIDE='' \
    FM_PROJECTS_OVERRIDE='' \
    FM_CONFIG_OVERRIDE='' \
    FM_SPAWN_NO_GUARD=1 \
    "$SPAWN" "$@" 2>&1
}

# Ship spawns carry an explicit delivery contract (SUPERVISOR.md section 7); the
# batch path takes one shared pair of flags for every pair.
run_ship_spawn() {
  run_spawn "$@" --mode no-mistakes --yolo off
}

# Every pair in a batch is dispatched even though the first one fails; the loop
# must not stop early. This is the load-bearing batch guarantee, kept explicit.
test_batch_dispatches_every_pair() {
  local out status
  out=$(run_ship_spawn nope-batch-a-z1=projects/none-a nope-batch-b-z2=projects/none-b)
  status=$?
  [ "$status" -ne 0 ] || fail "batch with missing briefs should exit non-zero"
  printf '%s\n' "$out" | grep -F 'batch: FAILED to spawn nope-batch-a-z1 (projects/none-a)' >/dev/null \
    || fail "first pair was not dispatched/reported"
  printf '%s\n' "$out" | grep -F 'batch: FAILED to spawn nope-batch-b-z2 (projects/none-b)' >/dev/null \
    || fail "second pair was not dispatched/reported (loop stopped early?)"
  pass "batch dispatch re-execs and reports every id=repo pair"
}

# Boundary cases for batch detection. Each row:
#   <label>|<batch yes/no>|<expect substring>|<args>
# batch=yes -> a 'batch:' line must appear; batch=no -> it must not.
test_batch_mode_boundaries() {
  local label batch expect args out status
  while IFS='|' read -r label batch expect args; do
    [ -n "$label" ] || continue
    # shellcheck disable=SC2086  # args is an intentional word-split arg list
    out=$(run_ship_spawn $args)
    status=$?
    [ "$status" -ne 0 ] || fail "$label: expected non-zero exit"
    if [ -n "$expect" ]; then
      printf '%s\n' "$out" | grep -F "$expect" >/dev/null || fail "$label: missing '$expect'"
    fi
    case "$batch" in
      yes) printf '%s\n' "$out" | grep -F 'batch:' >/dev/null || fail "$label: did not enter batch dispatch" ;;
      no)  printf '%s\n' "$out" | grep -F 'batch:' >/dev/null && fail "$label: wrongly entered batch dispatch" ;;
    esac
  done <<'ROWS'
single id=repo pair routes through batch|yes|batch: FAILED to spawn nope-batch-solo-z3 (projects/none-solo)|nope-batch-solo-z3=projects/none-solo
non-pair arg in batch is rejected|yes|batch dispatch expects every argument as id=repo; got 'bogus-no-equals'|nope-batch-mix-z5=projects/none-mix bogus-no-equals
plain '<id> <repo>' is single-task|no||nope-single-z4 projects/none-single
id part containing '/' is not a pair|no||weird/id-z6=projects/none projects/none
ROWS
  pass "batch detection: single pair batches, non-pair rejected, single-task and slash-id stay single"
}

# A projects/ path is resolved through the firstmate home, never the caller cwd,
# before the missing-brief check. One row per home-scoping override.
test_projects_path_scoping() {
  local label use_override id home projects out status expected
  while IFS='|' read -r label use_override id; do
    [ -n "$label" ] || continue
    home="$TMP_ROOT/$id home"
    projects="$TMP_ROOT/$id projects"
    mkdir -p "$home/data" "$projects/alpha"
    git -C "$projects/alpha" init -q || fail "$label: could not initialize project fixture"
    git -c user.name=test -c user.email=test@example.com -C "$projects/alpha" commit -q --allow-empty -m init || fail "$label: could not commit project fixture"
    if [ "$use_override" = yes ]; then
      out=$(FM_ROOT_OVERRIDE='' FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' FM_CONFIG_OVERRIDE='' \
        FM_HOME="$home" FM_PROJECTS_OVERRIDE="$projects" FM_SPAWN_NO_GUARD=1 \
        "$SPAWN" "$id" projects/alpha codex --mode no-mistakes --yolo off 2>&1)
    else
      mkdir -p "$home/projects/alpha"
      git -C "$home/projects/alpha" init -q || fail "$label: could not initialize home project fixture"
      git -c user.name=test -c user.email=test@example.com -C "$home/projects/alpha" commit -q --allow-empty -m init || fail "$label: could not commit home project fixture"
      out=$(FM_ROOT_OVERRIDE='' FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' FM_PROJECTS_OVERRIDE='' FM_CONFIG_OVERRIDE='' \
        FM_HOME="$home" FM_SPAWN_NO_GUARD=1 \
        "$SPAWN" "$id" projects/alpha codex --mode no-mistakes --yolo off 2>&1)
    fi
    status=$?
    [ "$status" -ne 0 ] || fail "$label: spawn with missing brief should fail"
    expected="error: task $id has no brief at inaccessible data path $home/data/$id/brief.md"
    printf '%s\n' "$out" | grep -F "$expected" >/dev/null \
      || fail "$label: projects/alpha was not resolved through the home before the brief check"
    printf '%s\n' "$out" | grep -F 'cd: projects/alpha' >/dev/null \
      && fail "$label: spawn resolved projects/alpha from the caller cwd"
  done <<'ROWS'
FM_HOME scopes projects/|no|nope-home-z7
FM_PROJECTS_OVERRIDE scopes projects/|yes|nope-override-z8
ROWS
  pass "projects/ paths are scoped through the firstmate home for single-task spawn"
}

# A ship batch carries one shared delivery contract. Missing flags must stop the
# whole batch before any pair is dispatched, so a batch can never launch workers
# whose delivery posture was never decided.
test_batch_requires_the_shared_delivery_contract() {
  local out status
  out=$(run_spawn nope-batch-nomode-z9=projects/none-a nope-batch-nomode-z10=projects/none-b)
  status=$?
  [ "$status" -ne 0 ] || fail "a ship batch without --mode should exit non-zero"
  printf '%s\n' "$out" | grep -F 'ship spawns require --mode' >/dev/null \
    || fail "batch refusal did not name the missing delivery mode"
  printf '%s\n' "$out" | grep -F 'batch:' >/dev/null \
    && fail "batch dispatched pairs despite an undecided delivery contract"

  out=$(run_spawn nope-batch-noyolo-z11=projects/none-a --mode direct-PR)
  status=$?
  [ "$status" -ne 0 ] || fail "a ship batch without --yolo should exit non-zero"
  printf '%s\n' "$out" | grep -F 'ship spawns require --yolo' >/dev/null \
    || fail "batch refusal did not name the missing merge posture"
  pass "batch dispatch requires the shared ship delivery contract before any pair runs"
}

# A scout batch has no delivery contract to share, so the flags are refused rather
# than accepted and ignored.
test_scout_batch_refuses_delivery_flags() {
  local out status
  out=$(run_spawn nope-batch-scout-z12=projects/none-a --scout --mode direct-PR --yolo on)
  status=$?
  [ "$status" -ne 0 ] || fail "a scout batch carrying delivery flags should exit non-zero"
  printf '%s\n' "$out" | grep -F 'applies only to ship spawns' >/dev/null \
    || fail "scout batch did not refuse the delivery flags"
  pass "scout batch refuses ship delivery flags instead of ignoring them"
}


test_changed_requires_publication() {
  local home project id effect brief out
  home="$TMP_ROOT/changed-home"
  project="$home/projects/alpha"
  mkdir -p "$home/data" "$project"
  git -C "$project" init -q || fail 'fixture init'
  git -c user.name=test -c user.email=test@example.com -C "$project" commit -q --allow-empty -m init || fail 'fixture commit'
  for effect in none nonpublish publish explicit combined prohibition; do
    id="changed-$effect-z1"
    case "$effect" in
      none) FM_HOME="$home" bash "$ROOT/bin/fm-brief.sh" "$id" alpha --mode direct-PR >/dev/null ;;
      nonpublish) FM_HOME="$home" bash "$ROOT/bin/fm-brief.sh" "$id" alpha --mode direct-PR --effect 'deploy locally' >/dev/null ;;
      publish) FM_HOME="$home" bash "$ROOT/bin/fm-brief.sh" "$id" alpha --mode direct-PR --publish >/dev/null ;;
      explicit) FM_HOME="$home" bash "$ROOT/bin/fm-brief.sh" "$id" alpha --mode direct-PR --effect 'publish the release' >/dev/null ;;
      combined) FM_HOME="$home" bash "$ROOT/bin/fm-brief.sh" "$id" alpha --mode direct-PR --publish --effect 'deploy locally' >/dev/null ;;
      prohibition) FM_HOME="$home" bash "$ROOT/bin/fm-brief.sh" "$id" alpha --mode direct-PR >/dev/null ;;
    esac
    brief="$home/data/$id/brief.md"
    python3 - "$brief" "$effect" <<'PYBRIEF'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text().replace('{TASK}', 'Fix a defect.').replace('{FIRSTMATE_SPEC}', 'Run bin/fm-test-run.sh --changed --base main.').replace('{CAPTAIN_REQUIREMENTS}', '1. Fix a defect.')
if sys.argv[2] == 'prohibition':
    s = s.replace('Run bin/fm-test-run.sh --changed --base main.', 'NO corras bin/fm-test-run.sh --changed.')
p.write_text(s)
PYBRIEF
    out=$(FM_ROOT_OVERRIDE='' FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' FM_CONFIG_OVERRIDE='' FM_PROJECTS_OVERRIDE='' \
      FM_HOME="$home" FM_SPAWN_NO_GUARD=1 "$SPAWN" "$id" projects/alpha codex --mode direct-PR --yolo off --model gpt-6.1-terra --effort medium --base-branch wrong 2>&1)
    case "$effect" in
      none|nonpublish) printf '%s\n' "$out" | grep -F 'use targeted tests' >/dev/null || fail "$effect must reject batch: $out" ;;
      *) printf '%s\n' "$out" | grep -F 'must record Base branch' >/dev/null || fail "$effect must pass batch guard: $out" ;;
    esac
  done
  pass 'changed batch requires a publication effect'
}

test_task_set_pipe_and_holder() (
  local home="$TMP_ROOT/input-pipe"
  mkdir -p "$home/state" "$home/data" "$home/project" "$home/config" "$home/tools"
  cat > "$home/tools/cat" <<'HELPER'
#!/usr/bin/env bash
if [ "$#" = 1 ] && [ "$1" = "$FM_HOME/state/.task-set.lock/role" ]; then
  # Distinguish EOF from an open caller pipe. Refuse this fixture's role
  # publication before it can proceed to a backend or a real allocation.
  python3 -IB -c 'import os, select, sys
from pathlib import Path
ready = select.select([0], [], [], 2)[0]
Path(sys.argv[1]).write_text("end" if ready and not os.read(0, 1) else "blocked")' "$FM_HOME/reader"
  exit 1
fi
exec /bin/cat "$@"
HELPER
  chmod +x "$home/tools/cat"
  FM_HOME="$home" FM_ROOT_OVERRIDE='' FM_CONFIG_OVERRIDE='' FM_DATA_OVERRIDE='' FM_STATE_OVERRIDE='' \
    FM_SPAWN_NO_GUARD=1 python3 -IB - "$SPAWN" "$home" <<'PY' || fail "task-set input or owner changed"
import os
from pathlib import Path
import subprocess
import sys
import time

spawn, home = map(Path, sys.argv[1:])
lock = home / "state/.task-set.lock"
command = ["bash", spawn, "queued-spawn", home / "project", "--scout"]
owner = subprocess.Popen(["bash", "-c", '''
set -eu
. "$1"
fm_lock_try_acquire "$2"
fm_lock_set_role "$2" task-spawn
: > "$3"
read -r pending
''', "fixture-private-argument", spawn.parent / "fm-wake-lib.sh", lock, home / "ready"],
                         stdin=subprocess.PIPE)
try:
    until = time.monotonic() + 40
    while not (home / "ready").is_file() and owner.poll() is None and time.monotonic() < until:
        time.sleep(0.1)
    assert (home / "ready").is_file() and int((lock / "pid").read_text()) == owner.pid
    other = subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60)
    assert other.returncode and f"role=task-spawn, recorded PID={owner.pid}, age=" in other.stderr, other.stderr
    assert "fixture-private-argument" not in other.stderr
    assert owner.poll() is None and int((lock / "pid").read_text()) == owner.pid
finally:
    if owner.poll() is None:
        owner.kill()
    owner.wait(timeout=15)
    owner.stdin.close()

# No EXIT trap ran. The exact former owner is gone. Leave the writer open
# until after the launch helper has finished to reproduce the original wait.
env = dict(os.environ, PATH=str(home / "tools") + os.pathsep + os.environ["PATH"])
with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                      env=env, text=True) as next_launch:
    try:
        assert next_launch.wait(timeout=60) != 0
        err = next_launch.stderr.read()
        assert "could not record task-set lock holder" in err, err
        assert (home / "reader").read_text() == "end"
        assert not lock.exists() and not (home / "state/queued-spawn.meta").exists()
    finally:
        if next_launch.poll() is None:
            next_launch.kill()
PY
  pass "contention identifies the holder, a killed owner releases its claim and helpers receive no caller pipe"
)

test_task_set_pipe_and_holder || exit 1
if [ "${FM_TEST_ONLY:-}" = task-set-input ]; then exit 0; fi
test_batch_dispatches_every_pair
test_batch_mode_boundaries
test_batch_requires_the_shared_delivery_contract
test_scout_batch_refuses_delivery_flags
test_projects_path_scoping

test_changed_requires_publication
