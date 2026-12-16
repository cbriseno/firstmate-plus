#!/usr/bin/env bash
# Contract tests for bin/fm-test-run.sh - the single owner of behavior suite
# selection, portable lane composition, bounded concurrency, budgets, timing
# markers, JSON artifacts, coverage guard, and aggregate exit status.
#
# These tests intentionally exercise the runner with fixtures, --list, and
# focused scheduler checks, not the complete Firstmate suite.
#
# Cases set PATH for one command or in their own subshell and read it again
# in later cases, which SC2031 reports although no change is lost.
# shellcheck disable=SC2031
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RUNNER="$ROOT/bin/fm-test-run.sh"

assert_present "$RUNNER" "bin/fm-test-run.sh is missing"
[ -x "$RUNNER" ] || fail "bin/fm-test-run.sh must be executable"

test_list_all_exact_suite_coverage() {
  local listed expected missing extra f
  listed=$(FM_LIVE=1 "$RUNNER" --list --all | LC_ALL=C sort)
  expected=$(
    for f in "$ROOT"/tests/*.test.sh; do
      [ -f "$f" ] || continue
      printf 'tests/%s\n' "$(basename "$f")"
    done | LC_ALL=C sort
  )
  [ -n "$listed" ] || fail "--list --all printed nothing"
  missing=$(LC_ALL=C comm -23 <(printf '%s\n' "$expected") <(printf '%s\n' "$listed") || true)
  extra=$(LC_ALL=C comm -13 <(printf '%s\n' "$expected") <(printf '%s\n' "$listed") || true)
  [ -z "$missing" ] || fail "--list --all missing scripts: $missing"
  [ -z "$extra" ] || fail "--list --all unexpected scripts: $extra"
  # No duplicates.
  [ "$(printf '%s\n' "$listed" | uniq | wc -l | tr -d ' ')" = \
    "$(printf '%s\n' "$listed" | wc -l | tr -d ' ')" ] \
    || fail "--list --all must not duplicate scripts"
  pass "exact suite coverage: --all lists every tests/*.test.sh once"
}

test_family_selection() {
  local listed line
  listed=$("$RUNNER" --list --family pure-contract-unit)
  [ -n "$listed" ] || fail "--family pure-contract-unit selected nothing"
  printf '%s\n' "$listed" | grep -Fq 'tests/fm-test-run.test.sh' \
    || fail "pure-contract-unit must include fm-test-run.test.sh"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      tests/*.test.sh) ;;
      *) fail "family selection produced non-test path: $line" ;;
    esac
  done <<<"$listed"
  # Family mode must not equal the complete suite for a narrow family.
  local all_count fam_count
  all_count=$("$RUNNER" --list --all | wc -l | tr -d ' ')
  fam_count=$(printf '%s\n' "$listed" | wc -l | tr -d ' ')
  [ "$fam_count" -lt "$all_count" ] \
    || fail "pure-contract-unit must be a proper subset of --all"
  pass "family selection returns a proper subset of the suite"
}

test_single_script_selection() {
  local listed
  listed=$("$RUNNER" --list tests/fm-lint.test.sh)
  [ "$listed" = "tests/fm-lint.test.sh" ] \
    || fail "single-script list expected tests/fm-lint.test.sh, got: $listed"
  pass "single-script selection lists exactly that path"
}

test_changed_file_selection_is_conservative() {
  local listed all_count fam_count listed_count
  # A path-mapped pure unit should not expand to --all.
  listed=$("$RUNNER" --list --family pure-contract-unit)
  all_count=$("$RUNNER" --list --all | wc -l | tr -d ' ')
  fam_count=$(printf '%s\n' "$listed" | wc -l | tr -d ' ')
  [ "$fam_count" -lt "$all_count" ] || fail "changed-informed pure family still full suite"
  # Directly exercise --changed: empty or partial selection is ok; must not
  # exceed the suite and must never silently become --all by accident.
  listed=$("$RUNNER" --list --changed --base HEAD 2>/dev/null || true)
  if [ -n "$listed" ]; then
    listed_count=$(printf '%s\n' "$listed" | wc -l | tr -d ' ')
    [ "$listed_count" -le "$all_count" ] || fail "changed selection larger than suite"
  fi
  # A single test path selects only that script (same contract as a
  # tests/*.test.sh change entry in the map).
  listed=$("$RUNNER" --list tests/fm-brief.test.sh)
  [ "$listed" = "tests/fm-brief.test.sh" ] \
    || fail "test-file-only change contract should select one script"
  pass "changed-file selection stays conservative (never silent full suite)"
}

init_changed_fixture_repo() {
  local repo=$1 script
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$ROOT/bin/fm_test_slots.py" "$ROOT/bin/fm_test_selection.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$ROOT/tests/fm-test-home.sh" "$repo/tests/"
  chmod +x "$repo/bin/fm-test-run.sh"
  for script in \
    fm-brief.test.sh \
    fm-ask-user-authority.test.sh \
    fm-documentation-audiences.test.sh \
    fm-test-isolation-proof.test.sh \
    fm-test-run.test.sh \
    fm-test-fixtures.test.sh \
    fm-cd-pretool-check.test.sh \
    fm-daemon.test.sh \
    fm-harness-adapter-instructions-live-e2e.test.sh \
    fm-harness-adapter-references.test.sh \
    fm-backend-herdr-smoke.test.sh \
    fm-secondmate-safety.test.sh \
    fm-session-start.test.sh \
    fm-backend.test.sh \
    fm-pr-merge.test.sh \
    fm-procevent-quota.test.sh \
    fm-quota-choose.test.sh \
    fm-watch-recovery-loop.test.sh \
    fm-supervision-host-drain.test.sh \
    fm-supervision-host.test.sh \
    fm-afk-return.test.sh \
    fm-bearings-snapshot.test.sh \
    fm-control-herdr-smoke.test.sh \
    fm-spawn-worktree-settle.test.sh; do
    printf '#!/usr/bin/env bash\n# tests/lib.sh\n' >"$repo/tests/$script"
    chmod +x "$repo/tests/$script"
  done
  : >"$repo/tests/lib.sh"
  : >"$repo/tests/fm-backend-herdr-eventwait.test.py"
  : >"$repo/bin/fm-supervisor-target-lib.sh"
  : >"$repo/bin/fm-control-lib.sh"
  : >"$repo/bin/fm-procevent-quota.sh"
  : >"$repo/bin/fm-quota-axi-lib.sh"
  : >"$repo/bin/fm-quota-choose.sh"
  : >"$repo/bin/unmapped-source.sh"
  # A shared top-level test fixture read by two suites in different families,
  # beside a tests/ file nothing reads at all.
  : >"$repo/tests/shared-probe-fixture.sh"
  : >"$repo/tests/unread-thing.sh"
  : >"$repo/tests/unread-helpers.sh"
  printf '# shared-probe-fixture.sh\n' >>"$repo/tests/fm-pr-merge.test.sh"
  printf '# shared-probe-fixture.sh\n' >>"$repo/tests/fm-secondmate-safety.test.sh"
  # A nested fixture whose consuming suite names only the fixture directory,
  # the shape the tests/fixtures/<dir>/ arm is keyed for.
  mkdir -p "$repo/tests/fixtures/demo"
  : >"$repo/tests/fixtures/demo/demo-fixture.sh"
  printf '# tests/fixtures/demo\n' >>"$repo/tests/fm-spawn-worktree-settle.test.sh"
  # A shared helper with no curated family of its own, named by exactly ONE
  # script of the expensive real-Herdr family and consumed by one curated
  # watcher script. This is the shape that made a one-line helper change select
  # every real-Herdr E2E.
  : >"$repo/bin/shared-probe-lib.sh"
  printf '# shared-probe-lib.sh\n' >>"$repo/tests/fm-backend-herdr-smoke.test.sh"
  # shellcheck disable=SC2016  # literal fixture text: the reference must reach
  # the file verbatim so the changed-file scan can find it, not expand here.
  printf '. "$ROOT/bin/shared-probe-lib.sh"\n' >"$repo/bin/fm-watch-probe.sh"
  printf '# .claude/settings.json\n# bin/lib/fm-branch-dispatch.ts\n' \
    >>"$repo/tests/fm-cd-pretool-check.test.sh"
  printf '# bin/lib/fm-branch-dispatch.ts\n' >>"$repo/tests/fm-watch-recovery-loop.test.sh"
  mkdir -p "$repo/.agents/skills/worker-contract" "$repo/worker"
  : >"$repo/worker/report-theme.html"
  : >"$repo/.agents/skills/worker-contract/theme-tokens.json"
  mkdir -p \
    "$repo/.agents/skills/example" \
    "$repo/.agents/skills/harness-adapters/references/common" \
    "$repo/.claude" "$repo/bin/lib" "$repo/docs" "$repo/src"
  : >"$repo/.agents/skills/example/SKILL.md"
  : >"$repo/.agents/skills/harness-adapters/SKILL.md"
  : >"$repo/.agents/skills/harness-adapters/references/common/dispatch.md"
  : >"$repo/.claude/settings.json"
  : >"$repo/bin/lib/fm-branch-dispatch.ts"
  : >"$repo/bin/lib/fm-branch-dispatch.ts"
  mkdir -p "$repo/bin/lib"
  : >"$repo/bin/lib/fm-async-exec.ts"
  : >"$repo/docs/fm-test-isolation-proof.md"
  : >"$repo/CONTRIBUTING.md"
  : >"$repo/src/unmapped.ts"
  git -C "$repo" init -q
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm baseline
}

test_suite_home_is_confined() {
  local world repo outside out
  world=$(fm_test_tmproot fm-test-run-home)
  repo="$world/repo"
  outside="$world/operator"
  init_changed_fixture_repo "$repo"
  mkdir -p "$outside/state" "$outside/config" "$outside/data" "$outside/projects"
  printf 'untouched\n' > "$outside/state/witness"
  cp "$ROOT/bin/fm-wake-lib.sh" "$ROOT/bin/fm-path-lib.sh" "$repo/bin/"
  cat > "$repo/tests/probe.test.sh" <<'SH'
#!/usr/bin/env bash
set -eu
. ./bin/fm-wake-lib.sh
[ "$STATE" = "$FM_HOME/state" ]
[ "$FM_HOME" != "$PROBE_OPERATOR" ]
[ -z "${TASKS_AXI_FILE:-}" ]
printf 'fixture\n' > "$STATE/witness"
[ "$(cat "$STATE/witness")" = fixture ]
SH
  out=$(FM_HOME="$outside" FM_STATE_OVERRIDE="$outside/state" TASKS_AXI_FILE="$outside/data/backlog.md" \
    PROBE_OPERATOR="$outside" "$repo/bin/fm-test-run.sh" tests/probe.test.sh) ||
    fail "the normal runner did not select its own home: $out"

  cat > "$repo/tests/probe.test.sh" <<'SH'
#!/usr/bin/env bash
FM_HOME="$PROBE_OPERATOR" bash -c '. ./bin/fm-wake-lib.sh' || :
FM_STATE_OVERRIDE="$PROBE_OPERATOR/alias" bash -c '. ./bin/fm-wake-lib.sh' || :
SH
  ln -s "$outside/state" "$outside/alias"
  if out=$(FM_HOME="$outside" PROBE_OPERATOR="$outside" "$repo/bin/fm-test-run.sh" tests/probe.test.sh); then
    fail "the runner passed an attempted operator home selection: $out"
  fi
  assert_contains "$out" "test home isolation: FM_HOME resolved to $outside" "explicit home reselection was not refused"
  assert_contains "$out" "test home isolation: FM_STATE_OVERRIDE resolved to $outside/state" "redirected state alias was not refused"
  [ "$(cat "$outside/state/witness")" = untouched ] || fail "operator-state witness changed"
  [ ! -e "$outside/state/.wake-queue" ] || fail "operator wake queue was created"
  pass "the runner defaults to a private Firstmate home and fails attempted escapes"
}

test_numbered_parts_follow_their_base_suite() {
  local repo listed out
  repo=$(fm_test_tmproot fm-part-selection)
  init_changed_fixture_repo "$repo"
  printf '#!/usr/bin/env bash\necho base-ran\n' > "$repo/tests/fm-secondmate-safety.test.sh"
  printf '#!/usr/bin/env bash\necho part-ran\n' > "$repo/tests/fm-secondmate-safety-part01.test.sh"
  chmod +x "$repo/tests/fm-secondmate-safety"*.test.sh
  git -C "$repo" add tests/fm-secondmate-safety-part01.test.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm 'add part fixture'
  listed=$("$repo/bin/fm-test-run.sh" --list tests/fm-secondmate-safety.test.sh)
  assert_contains "$listed" 'tests/fm-secondmate-safety-part01.test.sh' "selecting a base omitted its part"
  listed=$("$repo/bin/fm-test-run.sh" --list --family secondmate)
  assert_contains "$listed" 'tests/fm-secondmate-safety-part01.test.sh' "a numbered part lost its base family"
  listed=$("$repo/bin/fm-test-run.sh" --list --changed --base HEAD)
  assert_contains "$listed" 'tests/fm-secondmate-safety-part01.test.sh' "a changed base omitted its part"
  listed=$("$repo/bin/fm-test-run.sh" --list tests/fm-secondmate-safety-part01.test.sh)
  [ "$listed" = 'tests/fm-secondmate-safety-part01.test.sh' ] || fail "selecting one part expanded the base suite"
  out=$(FM_LIVE=0 "$repo/bin/fm-test-run.sh" tests/fm-secondmate-safety.test.sh) || fail "partitioned suite failed: $out"
  assert_contains "$out" 'base-ran' "base suite did not run"
  assert_contains "$out" 'part-ran' "numbered part did not run"
  assert_contains "$out" 'FM_TEST_SUMMARY total=2 failed=0' "partitioned selection did not run exactly twice"
  pass "numbered parts inherit their base family and run with a named base"
}

test_focused_base_runs_once() {
  local repo base part runner listed out
  repo=$(fm_test_tmproot fm-focused-selection)
  init_changed_fixture_repo "$repo"
  runner="$repo/bin/fm-test-run.sh"
  base=tests/fm-secondmate-safety.test.sh
  part=tests/fm-secondmate-safety-part01.test.sh
  local -x FM_TEST_LOCK_DIR FM_TEST_HOST_LOCKED=0 FM_TEST_PUBLISH=0
  FM_TEST_LOCK_DIR=$(fm_test_tmproot fm-focused-locks)
  local -x FM_TEST_ONLY='' FM_TEST_SUITE_PART=''
  cat > "$repo/$base" <<'SH'
#!/usr/bin/env bash
if [ -n "${FM_TEST_ONLY:-}" ]; then echo "case=$FM_TEST_ONLY"; exit 0; fi
echo "part=${FM_TEST_SUITE_PART:-default}"
SH
  cat > "$repo/$part" <<'SH'
#!/usr/bin/env bash
FM_TEST_SUITE_PART=1 exec bash tests/fm-secondmate-safety.test.sh
SH
  chmod +x "$repo/$part"
  git -C "$repo" add "$part"
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm 'add focus wrapper'
  listed=$(FM_TEST_SUITE_PART=1 "$runner" --list "$base")
  [ "$listed" = "$base" ] || fail "one part expanded to multiple scripts: $listed"
  listed=$(FM_TEST_ONLY=probe "$runner" --list-scheduled "$base")
  [ "$listed" = "$base" ] || fail "one case expanded to multiple scripts: $listed"
  out=$(FM_TEST_ONLY=probe "$runner" "$base") || fail "case selection failed: $out"
  assert_contains "$out" 'case=probe' "the runner lost the case"
  assert_contains "$out" 'FM_TEST_SUMMARY total=1 failed=0' "the same case ran twice"
  out=$(FM_TEST_SUITE_PART=1 "$runner" "$base") || fail "part selection failed: $out"
  assert_contains "$out" 'part=1' "the runner lost the part"
  assert_contains "$out" 'FM_TEST_SUMMARY total=1 failed=0' "the same part ran twice"
  listed=$(FM_TEST_ONLY=probe "$runner" --list --changed --base HEAD)
  assert_contains "$listed" "$part" "a selector narrowed changed coverage"
  listed=$(FM_TEST_ONLY=probe "$runner" --list "$base" tests/fm-brief.test.sh)
  assert_contains "$listed" "$part" "a selector narrowed a multi-script request"
  listed=$(FM_TEST_SUITE_PART=1 FM_TEST_HOST_LOCKED=1 "$runner" --list "$base")
  assert_contains "$listed" "$part" "an enclosing suite narrowed its nested selection"
  out=$(FM_TEST_ONLY=probe FM_TEST_SUITE_PART=1 "$runner" --publish "$base") || fail "publication selection failed: $out"
  assert_contains "$out" 'part=default' "a selector narrowed the base during publication"
  assert_contains "$out" 'part=1' "a selector narrowed the part during publication"
  printf '#!/usr/bin/env bash\necho unrelated\n' > "$repo/$base"
  listed=$(FM_TEST_SUITE_PART=1 "$runner" --list "$base")
  assert_contains "$listed" "$part" "an unsupported selector narrowed the suite"
  pass "one focused base runs once and broader selections retain their parts"
}

test_running_launcher_keeps_its_reporter() {
  local repo rc=0
  repo=$(fm_test_tmproot fm-reporter-replacement)
  init_changed_fixture_repo "$repo"
  cat > "$repo/tests/fm-brief.test.sh" <<'SH'
#!/usr/bin/env bash
set -eu
printf 'started\n' >> "${FM_FIXTURE_LAUNCHER:?}.starts"
printf '#!/usr/bin/env bash\nexit 79\n' > "$FM_FIXTURE_LAUNCHER"
printf 'ok - updated the disposable runner in place\n'
SH
  FM_FIXTURE_LAUNCHER="$repo/bin/fm-test-run.sh" FM_TEST_REMOTE=0 FM_LIVE=0 \
    bash "$repo/bin/fm-test-run.sh" --json "$repo/result.json" tests/fm-brief.test.sh \
    > "$repo/result.log" 2>&1 || fail "running launcher failed after replacement: $(cat "$repo/result.log")"
  [ "$(cat "$repo/bin/fm-test-run.sh.starts")" = started ] || fail 'the suite ran more than once'
  assert_grep 'FM_TEST_SUMMARY total=1 failed=0 skipped_gate=0 ' "$repo/result.log" 'running launcher lost its summary'
  python3 - "$repo/result.json" <<'PY' || fail 'replacement lost the script receipt'
import json, sys
with open(sys.argv[1]) as report:
    row, = json.load(report)['scripts']
assert (row['path'], row['exit'], row['gate_skip']) == ('tests/fm-brief.test.sh', 0, False)
PY
  bash "$repo/bin/fm-test-run.sh" || rc=$?
  [ "$rc" = 79 ] || fail 'new invocation did not use the replacement launcher'
  pass 'a running suite reports once even if its launcher changes before completion'
}

if [ "${FM_TEST_ONLY:-}" = test_running_launcher_keeps_its_reporter ]; then
  test_running_launcher_keeps_its_reporter
  exit $?
fi

test_runner_removes_readonly_worker_roots() {
  local repo out
  repo=$(fm_test_tmproot fm-readonly-worker)
  init_changed_fixture_repo "$repo"
  mkdir -p "$repo/tmp"
  cat > "$repo/tests/fm-secondmate-safety.test.sh" <<'SH'
#!/usr/bin/env bash
mkdir -p "$TMPDIR/readonly"
: > "$TMPDIR/readonly/file"
chmod 500 "$TMPDIR/readonly"
SH
  cp "$repo/tests/fm-secondmate-safety.test.sh" "$repo/tests/fm-secondmate-safety-part01.test.sh"
  chmod +x "$repo/tests/fm-secondmate-safety"*.test.sh
  out=$(TMPDIR="$repo/tmp" FM_LIVE=0 "$repo/bin/fm-test-run.sh" tests/fm-secondmate-safety.test.sh 2>&1) \
    || fail "readonly worker fixture failed: $out"
  [ -z "$(find "$repo/tmp" -maxdepth 1 -name 'fm-test-run.*' -print -quit)" ] \
    || fail "runner left a read-only worker root behind: $out"
  pass "runner removes read-only fixture directories from worker roots"
}

# An operator stopping a run sends TERM to the runner, and a name match such as
# `pkill -f fm-test-run.sh` also reaches the forked workers that share its
# command line, but not the bounded suites below them. The runner must stop
# those suites while their TMPDIR still exists, then remove its scratch:
# removing a live suite's TMPDIR once made a suite resolve an empty fixture root
# to its checkout and delete it.
test_interrupted_run_stops_live_suites_before_removing_their_tmpdir() {
  local repo runner_pid pids i suite_pid
  repo=$(fm_test_tmproot fm-interrupted-run)
  init_changed_fixture_repo "$repo"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$ROOT/bin/fm_test_slots.py" "$repo/bin/"
  mkdir -p "$repo/tmp"
  cat > "$repo/tests/fm-secondmate-safety.test.sh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$\$" > "$repo/suite.pid"
trap 'if [ -d "\$TMPDIR" ]; then echo present; else echo gone; fi > "$repo/tmpdir-at-term"; exit 143' TERM
i=0
while [ "\$i" -lt 200 ]; do sleep 0.1; i=\$((i + 1)); done
SH
  chmod +x "$repo/tests/fm-secondmate-safety.test.sh"
  # The fixture must start within ten seconds; host slot admission has its own
  # tests, and on a busy host it held this one back past that bound.
  TMPDIR="$repo/tmp" FM_LIVE=0 FM_TEST_SKIP_HOST_LOCK=1 "$repo/bin/fm-test-run.sh" --per-script-timeout-secs 60 \
    tests/fm-secondmate-safety.test.sh >"$repo/runner.log" 2>&1 &
  runner_pid=$!
  i=0
  while [ "$i" -lt 100 ] && [ ! -s "$repo/suite.pid" ]; do sleep 0.1; i=$((i + 1)); done
  [ -s "$repo/suite.pid" ] || fail "the fixture suite never started: $(cat "$repo/runner.log")"
  suite_pid=$(cat "$repo/suite.pid")
  pids=$(ps -ww -eo pid=,args= | FM_MATCH="$repo/bin/fm-test-run.sh" \
    awk 'index($0, ENVIRON["FM_MATCH"]) { print $1 }')
  [ -n "$pids" ] || fail "no runner process matched its command line"
  # shellcheck disable=SC2086 # one argument per pid
  kill -s TERM $pids 2>/dev/null
  wait "$runner_pid" 2>/dev/null
  i=0
  while [ "$i" -lt 50 ] && kill -0 "$suite_pid" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
  if kill -0 "$suite_pid" 2>/dev/null; then
    kill -s KILL "$suite_pid" 2>/dev/null
    fail "an interrupted run left its live suite running"
  fi
  [ "$(cat "$repo/tmpdir-at-term" 2>/dev/null)" = present ] ||
    fail "the suite was not stopped while its TMPDIR still existed: $(cat "$repo/tmpdir-at-term" 2>/dev/null || echo 'never stopped')"
  [ -z "$(find "$repo/tmp" -maxdepth 1 -name 'fm-test-run.*' -print -quit)" ] ||
    fail "an interrupted run left its scratch behind"
  pass "an interrupted run stops its live suites before removing their TMPDIR"
}

test_cancel_registered_parallel_wait() {
  local repo
  repo=$(fm_test_tmproot fm-cancel-parallel)
  init_changed_fixture_repo "$repo"
  python3 -B - "$repo" <<'PY' || fail "registered parallel cancellation lost cleanup"
import fcntl
import os
from pathlib import Path
import subprocess
import sys
import time

root = Path(sys.argv[1]).resolve()
runner = str(root / "bin/fm-test-run.sh")
locks = root / "locks"
locks.mkdir()
tmp = root / "tmp"
tmp.mkdir()
env = dict(os.environ, FM_TEST_LOCK_DIR=str(locks), TMPDIR=str(tmp), FM_LIVE="0",
           FM_TEST_REMOTE="0", FM_TEST_HOST_LOCKED="0", FM_USAGE_PROFILE="off")
for name in ("FM_TEST_SKIP_HOST_LOCK", "FM_TEST_ONLY", "FM_TEST_SLOT_TOKEN", "FM_TEST_SUITE_PART"):
    env.pop(name, None)
# Reserve all private fixture slots except one. The same run must close a
# live suite and another worker still awaiting admission.
slots = int(subprocess.check_output([runner, "--host-test-slots"], env=env))
held = []
for slot in range(2, slots + 1):
    handle = (locks / f"firstmate-test-{os.getuid()}-{slot}.lock").open("a")
    fcntl.flock(handle, fcntl.LOCK_EX)
    held.append(handle)
scripts = ["tests/fm-brief.test.sh", "tests/fm-cd-pretool-check.test.sh"]
for script in scripts:
    (root / script).write_text("""#!/usr/bin/env bash
trap 'test -d "$TMPDIR" && echo closed > closed; exit 143' TERM
echo started > started
for ((i=0; i<400; i++)); do sleep 0.1; done
""")
def cancel(queued_only):
    proc = subprocess.Popen([runner, "--jobs", "2", *scripts], env=env, cwd=root,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    try:
        reg = locks / f"firstmate-testrun-{os.getuid()}-{proc.pid}"
        for _ in range(300):
            if reg.with_suffix(".activity").is_file():
                scratch = Path(reg.with_suffix(".activity").read_text().splitlines()[0])
                if ((scratch / "slot-wait-noticed").exists() and (scratch / "w2").is_dir()
                        and (queued_only or (root / "started").exists())):
                    break
            assert proc.poll() is None
            time.sleep(.05)
        else:
            raise AssertionError("concurrent workers did not reach their reservations")
        time.sleep(.6)
        subprocess.run([runner, "--cancel-run", str(root), str(proc.pid), str(scratch)],
                       env=env, cwd=root, timeout=30, check=True)
        out = proc.communicate(timeout=20)[0]
        assert proc.returncode in (-15, 143), (proc.returncode, out)
        assert (root / "started").exists() == (not queued_only), out
        assert (root / "closed").exists() == (not queued_only), out
        assert not scratch.exists() and not reg.with_suffix(".root").exists(), out
        assert not reg.with_suffix(".activity").exists(), out
        assert "No such file or directory" not in out and "longjmp" not in out, out
    finally:
        if proc.poll() is None:
            proc.terminate()
            proc.wait(timeout=25)

cancel(False)
# Repeat with every worker queued. No running suite delays cleanup while
# the waiters are releasing their reservations.
for marker in ("started", "closed"):
    (root / marker).unlink()
with (locks / f"firstmate-test-{os.getuid()}-1.lock").open("a") as handle:
    fcntl.flock(handle, fcntl.LOCK_EX)
    cancel(True)
PY
  pass "cancelling a registered parallel wait closes the suite before retiring its scratch"
}

if [ "${FM_TEST_ONLY:-}" = test_cancel_registered_parallel_wait ]; then
  test_cancel_registered_parallel_wait
  exit 0
fi

test_cancel_stops_only_the_runs_of_its_own_copy() {
  local a b locks i r sa sb
  a=$(fm_test_tmproot fm-cancel-a)
  b=$(fm_test_tmproot fm-cancel-b)
  locks=$(fm_test_tmproot fm-cancel-locks)
  for r in "$a" "$b"; do
    init_changed_fixture_repo "$r"
    cp "$ROOT/bin/fm-timeout-lib.sh" "$r/bin/"
    mkdir -p "$r/tmp"
    cat > "$r/tests/fm-secondmate-safety.test.sh" <<SH
#!/usr/bin/env bash
printf '%s\\n' "\$\$" > "$r/suite.pid"
i=0
while [ "\$i" -lt 300 ]; do sleep 0.1; i=\$((i + 1)); done
SH
    chmod +x "$r/tests/fm-secondmate-safety.test.sh"
    TMPDIR="$r/tmp" FM_TEST_LOCK_DIR="$locks" FM_LIVE=0 "$r/bin/fm-test-run.sh" \
      --per-script-timeout-secs 60 tests/fm-secondmate-safety.test.sh >"$r/runner.log" 2>&1 &
  done
  for r in "$a" "$b"; do
    i=0
    while [ "$i" -lt 100 ] && [ ! -s "$r/suite.pid" ]; do sleep 0.1; i=$((i + 1)); done
    [ -s "$r/suite.pid" ] || fail "fixture suite never started in $r: $(cat "$r/runner.log")"
  done
  sa=$(cat "$a/suite.pid")
  sb=$(cat "$b/suite.pid")
  FM_TEST_LOCK_DIR="$locks" "$a/bin/fm-test-run.sh" --cancel >"$a/cancel.log" 2>&1 ||
    fail "--cancel failed: $(cat "$a/cancel.log")"
  i=0
  while [ "$i" -lt 50 ] && kill -0 "$sa" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
  if kill -0 "$sa" 2>/dev/null; then
    kill -s KILL "$sa" "$sb" 2>/dev/null
    fail "--cancel left its own copy's suite running"
  fi
  if ! kill -0 "$sb" 2>/dev/null; then
    fail "--cancel stopped another copy's suite"
  fi
  FM_TEST_LOCK_DIR="$locks" "$b/bin/fm-test-run.sh" --cancel >/dev/null 2>&1
  i=0
  while [ "$i" -lt 50 ] && kill -0 "$sb" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
  kill -s KILL "$sb" 2>/dev/null
  pass "--cancel stops only the runs of its own copy"
}

# Build a repository with a primary checkout and one linked worktree, each
# holding a runnable copy of the runner and a probe suite that records the fact
# that it ran. Untracked copies are enough: the runner resolves its root from
# its own path, and the probe is named explicitly.
init_primary_and_linked_worktree() {
  local repo=$1 linked=$2 tree
  fm_git_init_commit "$repo"
  git -C "$repo" worktree add --quiet -b linked-probe "$linked"
  for tree in "$repo" "$linked"; do
    mkdir -p "$tree/bin" "$tree/tests"
    cp "$RUNNER" "$tree/bin/fm-test-run.sh"
    cp "$ROOT/bin/fm-timeout-lib.sh" "$ROOT/bin/fm_test_slots.py" "$tree/bin/"
    cp "$ROOT/tests/git-config-helpers.sh" "$ROOT/tests/fm-test-home.sh" "$tree/tests/"
    chmod +x "$tree/bin/fm-test-run.sh"
    cat >"$tree/tests/probe.test.sh" <<PROBE
#!/usr/bin/env bash
echo "ok - probe suite"
: >"$tree/ran"
PROBE
    chmod +x "$tree/tests/probe.test.sh"
  done
}

# A task worker's isolated placement is checked once, when the task starts.
# Nothing re-checks it, so a worker that later changes directory into the
# repository's primary checkout would run this branch-switching suite in the one
# checkout every linked worktree resolves against. The runner refuses that.
test_task_marker_refuses_the_primary_checkout() {
  local tmp repo linked out rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-primary.XXXXXX")
  repo="$tmp/repo"
  linked="$tmp/linked"
  init_primary_and_linked_worktree "$repo" "$linked"

  # Marker set, primary checkout: refuse, name the primary, and run nothing.
  out=$(FM_TASK_ID=probe-task "$repo/bin/fm-test-run.sh" tests/probe.test.sh 2>&1) && rc=0 || rc=$?
  [ "$rc" -ne 0 ] || { fm_test_remove_tree "$tmp"; fail "the runner must refuse the primary checkout under a task marker"; }
  assert_contains "$out" "primary checkout" "refusal did not name the primary checkout"
  assert_contains "$out" "FM_TASK_ID=probe-task" "refusal did not name the task marker"
  assert_contains "$out" "task worktree" "refusal did not point at the task worktree"
  assert_not_contains "$out" "FM_TEST_BEGIN" "the refusal must happen before any suite runs"
  assert_absent "$repo/ran" "the refused run still executed a suite"

  # Marker set, linked worktree: the assigned placement, so the suite runs.
  FM_TASK_ID=probe-task "$linked/bin/fm-test-run.sh" tests/probe.test.sh >/dev/null 2>&1 \
    || { fm_test_remove_tree "$tmp"; fail "the runner must still run in a linked task worktree"; }
  assert_present "$linked/ran" "the linked-worktree run did not execute its suite"

  # No marker: a person in their own checkout is unaffected.
  "$repo/bin/fm-test-run.sh" tests/probe.test.sh >/dev/null 2>&1 \
    || { fm_test_remove_tree "$tmp"; fail "an unmarked run in the primary checkout must be unchanged"; }
  assert_present "$repo/ran" "the unmarked run did not execute its suite"

  # Inspection executes nothing, so it stays available even in the primary.
  rm -f "$repo/ran"
  out=$(FM_TASK_ID=probe-task "$repo/bin/fm-test-run.sh" --list tests/probe.test.sh 2>&1) \
    || { fm_test_remove_tree "$tmp"; fail "--list must remain available under a task marker"; }
  [ "$out" = "tests/probe.test.sh" ] \
    || { fm_test_remove_tree "$tmp"; fail "--list under a task marker printed: $out"; }
  assert_absent "$repo/ran" "--list must not execute a suite"

  fm_test_remove_tree "$tmp"
  pass "a task marker refuses execution in the primary checkout and leaves worktrees and inspection alone"
}

test_changed_runner_surfaces_select_their_family() {
  local tmp repo listed
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-owner-scope.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"

  # A change to the runner selects the WHOLE pure-contract-unit family, not
  # just its own contract test. The runner executes every script in that
  # family, so its own test passing proves its logic is right, not that the
  # suite it drives still runs. Narrowing this to the contract owners would
  # also make any wall-clock claim about the changed suite trivially true by
  # not running the work.
  printf '\n' >>"$repo/bin/fm-test-run.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD | LC_ALL=C sort)
  case "$listed" in
    *tests/fm-test-run.test.sh*) ;;
    *) fail "runner change did not select its own contract test: $listed" ;;
  esac
  case "$listed" in
    *tests/fm-brief.test.sh*) ;;
    *) fail "runner change did not select its pure-contract-unit family: $listed" ;;
  esac
  case "$listed" in
    *tests/fm-ask-user-authority.test.sh*) ;;
    *) fail "runner change did not select its pure-contract-unit family: $listed" ;;
  esac
  # The suite that proves the runner's per-suite fixture Git isolation lives in
  # the standalone family, which pure-contract-unit never reaches.
  case "$listed" in
    *tests/fm-test-fixtures.test.sh*) ;;
    *) fail "runner change did not select its fixture-isolation regression: $listed" ;;
  esac
  git -C "$repo" add bin/fm-test-run.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm runner-change

  # The same holds for the surfaces that document that contract.
  printf '\n' >>"$repo/docs/fm-test-isolation-proof.md"
  printf '\n' >>"$repo/CONTRIBUTING.md"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD | LC_ALL=C sort)
  case "$listed" in
    *tests/fm-documentation-audiences.test.sh*) ;;
    *) fail "documentation surface change did not select audience coverage: $listed" ;;
  esac
  case "$listed" in
    *tests/fm-brief.test.sh*) ;;
    *) fail "documentation surface change did not select its curated family: $listed" ;;
  esac

  fm_test_remove_tree "$tmp"
  pass "runner and its documentation surfaces select their curated family, not just their contract owners"
}

test_changed_prose_selects_audience_checks() {
  local tmp repo surface path listed
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-prose.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  for surface in CLAUDE AGENTS GROK_BOT; do
    path="$surface.md"
    printf '# Agent instructions\n' >"$repo/$path"
    git -C "$repo" add -- "$path"
    git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm instructions
    printf '\n' >>"$repo/$path"
    listed=$("$repo/bin/fm-test-run.sh" --list --changed --base HEAD) \
      || fail "changed selection rejected $path"
    assert_contains "$listed" 'tests/fm-documentation-audiences.test.sh' "$path selects audience coverage"
    git -C "$repo" checkout -- "$path"
  done

  printf 'A new guide\n' >"$repo/docs/nueva guía.rst"
  listed=$("$repo/bin/fm-test-run.sh" --list --changed --base HEAD) \
    || fail 'changed selection rejected an unmapped guide'
  [ "$listed" = 'tests/fm-documentation-audiences.test.sh' ] \
    || fail "an unmapped guide must select only audience coverage: $listed"
  fm_test_remove_tree "$tmp"
  pass 'root agent instructions and unmapped prose select audience coverage'
}

test_shell_line_ending_policy_selects_runner_contract() {
  local tmp repo listed
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-attributes.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  printf '*.sh text eol=lf\n' >"$repo/.gitattributes"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-test-run.test.sh" \
    "shell line-ending policy selects the runner contract"
  fm_test_remove_tree "$tmp"
  pass "shell line-ending policy selects runner coverage"
}

# A curated family records coupling, not every reader: a suite outside the
# watcher family that sources bin/fm-watch.sh went red unselected on 8 Dec.
test_changed_mapped_bin_selects_its_direct_readers() {
  local tmp repo listed
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-readers.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  : >"$repo/bin/fm-watch.sh"
  # shellcheck disable=SC2016 # The fixture sources its own literal $ROOT.
  printf '#!/usr/bin/env bash\n# tests/lib.sh\n. "$ROOT/bin/fm-watch.sh"\n' >"$repo/tests/fm-host-task.test.sh"
  git -C "$repo" add bin/fm-watch.sh tests/fm-host-task.test.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm watcher-reader
  printf '\n' >>"$repo/bin/fm-watch.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-host-task.test.sh" "a mapped bin path selects a direct reader outside its family"
  assert_contains "$listed" "tests/fm-watch-recovery-loop.test.sh" "a mapped bin path keeps its curated family"
  assert_not_contains "$listed" "tests/fm-quota-choose.test.sh" "a mapped bin path selects no unrelated suite"
  fm_test_remove_tree "$tmp"
  pass "a mapped bin path selects its curated family and its direct readers"
}

test_changed_dependency_selection_and_unmapped_failure() {
  local tmp repo listed rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-changed.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"

  printf '\n' >>"$repo/tests/lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-pr-merge.test.sh" "shared helper selects pr-forge dependents"
  assert_contains "$listed" "tests/fm-secondmate-safety.test.sh" "shared helper selects secondmate dependents"
  assert_contains "$listed" "tests/fm-bearings-snapshot.test.sh" "shared helper selects snapshot dependents"
  git -C "$repo" add tests/lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm helper-change

  printf '\n' >>"$repo/tests/git-config-helpers.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-pr-merge.test.sh" "git-config helper selects lib.sh dependents"
  assert_contains "$listed" "tests/fm-secondmate-safety.test.sh" "git-config helper selects secondmate dependents"
  assert_contains "$listed" "tests/fm-bearings-snapshot.test.sh" "git-config helper selects snapshot dependents"
  git -C "$repo" add tests/git-config-helpers.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm git-config-helper-change

  printf '\n' >>"$repo/tests/fm-backend-herdr-eventwait.test.py"
  listed=$(cd "$repo" && FM_LIVE=1 bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-backend-herdr-smoke.test.sh" "eventwait test selects Herdr coverage"
  assert_contains "$listed" "tests/fm-backend.test.sh" "eventwait test selects backend coverage"
  git -C "$repo" add tests/fm-backend-herdr-eventwait.test.py
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm eventwait-change

  printf '\n' >>"$repo/bin/fm-supervisor-target-lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-daemon.test.sh" "supervisor target selects daemon coverage"
  assert_contains "$listed" "tests/fm-afk-return.test.sh" "supervisor target selects afk coverage"
  git -C "$repo" add bin/fm-supervisor-target-lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm supervisor-change

  printf '\n' >>"$repo/.agents/skills/example/SKILL.md"
  printf '\n' >>"$repo/.claude/settings.json"
  printf '\n' >>"$repo/bin/lib/fm-branch-dispatch.ts"
  printf '\n' >>"$repo/bin/lib/fm-branch-dispatch.ts"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-ask-user-authority.test.sh" "skill source selects pure contract coverage"
  assert_contains "$listed" "tests/fm-cd-pretool-check.test.sh" "Claude source selects hook coverage"
  assert_contains "$listed" "tests/fm-supervision-host.test.sh" "shared branch module selects host coverage"
  assert_contains "$listed" "tests/fm-supervision-host-drain.test.sh" \
    "turn-end extension selects native-Windows shell coverage"
  git -C "$repo" add .agents .claude bin/lib
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm non-bin-source-change

  printf '\n' >>"$repo/bin/lib/fm-async-exec.ts"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-supervision-host-drain.test.sh" \
    "operational-input extension selects native-Windows shell coverage"
  git -C "$repo" add bin/lib/fm-async-exec.ts
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm operational-input-source-change

  printf '\n' >>"$repo/.agents/skills/harness-adapters/references/common/dispatch.md"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-harness-adapter-references.test.sh" "harness adapter reference selects portable structural coverage"
  assert_contains "$listed" "tests/fm-harness-adapter-instructions-live-e2e.test.sh" "harness adapter reference selects opt-in instruction coverage"
  git -C "$repo" add .agents/skills/harness-adapters
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm harness-adapter-reference-change

  printf '\n' >>"$repo/.agents/skills/harness-adapters/SKILL.md"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-harness-adapter-references.test.sh" "harness adapter router selects portable structural coverage"
  assert_contains "$listed" "tests/fm-harness-adapter-instructions-live-e2e.test.sh" "harness adapter router selects opt-in instruction coverage"
  git -C "$repo" add .agents/skills/harness-adapters/SKILL.md
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm harness-adapter-router-change

  printf '\n' >>"$repo/worker/report-theme.html"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-brief.test.sh" \
    "a worker contract report asset selects its brief contract coverage"
  git -C "$repo" add worker/report-theme.html
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm worker-contract-report-asset-change

  printf '\n' >>"$repo/.agents/skills/worker-contract/theme-tokens.json"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-brief.test.sh" \
    "a non-shell skill resource selects its portable contract coverage"
  git -C "$repo" add .agents/skills/worker-contract/theme-tokens.json
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm worker-contract-nonshell-asset-change

  printf '\n' >>"$repo/bin/fm-procevent-quota.sh"
  printf '\n' >>"$repo/bin/fm-quota-choose.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-procevent-quota.test.sh" \
    "quota process-event source selects its focused test"
  assert_contains "$listed" "tests/fm-quota-choose.test.sh" \
    "quota chooser source selects its focused test"
  git -C "$repo" add bin/fm-procevent-quota.sh bin/fm-quota-choose.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm quota-source-change

  printf '\n' >>"$repo/bin/fm-quota-axi-lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-procevent-quota.test.sh" \
    "shared quota validator selects process-event coverage"
  assert_contains "$listed" "tests/fm-quota-choose.test.sh" \
    "shared quota validator selects chooser coverage"
  git -C "$repo" add bin/fm-quota-axi-lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm quota-validator-change

  printf '\n' >>"$repo/bin/fm-control-lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-backend.test.sh" \
    "control library keeps backend coverage"
  assert_contains "$listed" "tests/fm-session-start.test.sh" \
    "control library keeps session coverage"
  assert_contains "$listed" "tests/fm-quota-choose.test.sh" \
    "control library selects chooser coverage"
  git -C "$repo" add bin/fm-control-lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm control-lib-change

  printf '\n' >>"$repo/bin/fm-timeout-lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-procevent-quota.test.sh" \
    "timeout library selects quota polling coverage"
  git -C "$repo" add bin/fm-timeout-lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm timeout-lib-change

  printf '\n' >>"$repo/src/unmapped.ts"
  set +e
  (cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "unmapped changed source must fail with exit 2, got $rc"
  grep -Fq 'no changed-test mapping for source path: src/unmapped.ts' "$tmp/err" \
    || fail "unmapped changed source failure is not actionable: $(cat "$tmp/err")"

  rm -f "$repo/src/unmapped.ts" "$repo/tests/unread-thing.sh" "$repo/tests/unread-helpers.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  [ -z "$listed" ] || fail "retired sources and helpers without consumers selected tests: $listed"
  fm_test_remove_tree "$tmp"
  pass "changed selection covers dependents, fails closed for live unmapped source, and accepts retired unconsumed source"
}

# A direct test reference is per-script evidence. Widening it to the referencing
# test's whole family is what turned a one-line change to a shared helper into
# every real-Herdr E2E, including scripts with no dependency on it at all.
# Consumer bin/ scripts must still resolve through the curated map, so recorded
# family-level coupling is not lost along the way.
test_changed_bin_reference_selects_per_script_not_per_family() {
  local tmp repo listed
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-changed-scope.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"

  printf '\n' >>"$repo/bin/shared-probe-lib.sh"
  listed=$(cd "$repo" && FM_LIVE=1 bin/fm-test-run.sh --list --changed --base HEAD)

  assert_contains "$listed" "tests/fm-backend-herdr-smoke.test.sh" \
    "the one gated script that names the helper must still be selected"
  case "$listed" in
    *tests/fm-control-herdr-smoke.test.sh*)
      fail "a single gated script's reference dragged in its whole family: $listed"
      ;;
  esac
  # The curated consumer keeps its family-level coupling.
  assert_contains "$listed" "tests/fm-daemon.test.sh" \
    "a curated consumer of the helper must still select its whole family"
  assert_contains "$listed" "tests/fm-watch-recovery-loop.test.sh" \
    "a curated consumer of the helper must still select its whole family"

  fm_test_remove_tree "$tmp"
  pass "a bin reference selects the referencing scripts, and consumers still select their curated families"
}

test_changed_batch_keeps_order_and_consumer_depth() {
  local tmp repo listed expected script
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-batch.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  for script in fm-notification-command fm-work-order fm-work fm-overseer-primary; do
    : >"$repo/tests/$script.test.sh"
  done
  : >"$repo/bin/fm_notice_task.py"
  : >"$repo/bin/leaf [1].sh"
  printf 'leaf [1].sh\n' >"$repo/bin/first-hop.sh"
  printf 'first-hop.sh\n' >"$repo/bin/second-hop.sh"
  printf 'second-hop.sh\n' >"$repo/bin/fm-watch-third.sh"
  printf 'leaf [1].sh\nsecond-hop.sh\n' >>"$repo/tests/fm-afk-return.test.sh"
  printf 'second-hop.sh\n' >>"$repo/tests/fm-backend.test.sh"
  printf 'leaf 1.sh\n' >>"$repo/tests/fm-brief.test.sh"
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm setup
  printf '\n' >>"$repo/bin/fm_notice_task.py"
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qam first
  printf '\n' >>"$repo/bin/fm_notice_task.py"
  printf '\n' >>"$repo/bin/leaf [1].sh"
  git -C "$repo" add -- 'bin/leaf [1].sh'
  : >"$repo/bin/fm_work_poll.py"
  listed=$("$repo/bin/fm-test-run.sh" --list --changed --base HEAD^) || fail 'mixed diff selection failed'
  expected=$(printf 'tests/%s.test.sh\n' fm-notification-command fm-afk-return fm-backend fm-work-order fm-work fm-overseer-primary)
  [ "$listed" = "$expected" ] || fail "wrong literal readers, depth, order or duplicate: $listed"
  fm_test_remove_tree "$tmp"
  pass 'mixed diffs retain literal readers and two consumer edges in first-seen order'
}

test_changed_codex_activity_selects_its_subjects() {
  local tmp repo script listed expected
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-codex-scope.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  expected=$(printf '%s\n' \
    tests/fm-codex-session-bind.test.sh tests/fm-busy-state.test.sh \
    tests/fm-busy-adapter-wiring.test.sh tests/fm-codex-hook-layer-live-e2e.test.sh \
    tests/fm-codex-activity-live-e2e.test.sh | LC_ALL=C sort)
  while IFS= read -r script; do
    printf '#!/usr/bin/env bash\n' >"$repo/$script"
  done <<<"$expected"
  : >"$repo/bin/fm-codex-activity.py"
  printf '# fm-codex-activity.py\n' >"$repo/bin/fm-spawn.sh"
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm codex-fixture
  printf '\n' >>"$repo/bin/fm-codex-activity.py"
  printf '\n' >>"$repo/tests/fm-codex-session-bind.test.sh"
  listed=$(FM_LIVE=0 "$repo/bin/fm-test-run.sh" --changed --base HEAD --list | LC_ALL=C sort)
  [ "$listed" = "$expected" ] || fail "Codex helper change must select exactly its five subjects: $listed"
  fm_test_remove_tree "$tmp"
  pass "a Codex helper change selects its subjects without expanding the spawn families"
}

# Exercise begin/end markers from real fixture processes to prove the automatic
# changed-suite default and its explicit serial override.
test_changed_uses_bounded_automatic_concurrency() {
  local tmp repo script serial_shape parallel_shape timeout_repo timeout_script expected_jobs rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-changed-consent.XXXXXX")
  # These fixtures exercise scheduler policy while the host can be fully booked.
  local -x FM_TEST_LOCK_DIR="$tmp" FM_TEST_HOST_LOCKED=0
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$repo/bin/fm-timeout-lib.sh"
  for script in fm-backend-herdr-smoke.test.sh fm-daemon.test.sh fm-watch-recovery-loop.test.sh; do
    cat >"$repo/tests/$script" <<'SH'
#!/usr/bin/env bash
sleep 1
echo "ok - concurrency consent fixture"
SH
    chmod +x "$repo/tests/$script"
  done
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm fixtures
  printf '\n' >>"$repo/bin/shared-probe-lib.sh"

  (cd "$repo" && bin/fm-test-run.sh --changed --base HEAD --json "$tmp/parallel.json") \
    >"$tmp/parallel.out" 2>"$tmp/parallel.err" \
    || fail "default changed fixture run failed: $(cat "$tmp/parallel.err")"
  parallel_shape=$(grep -E '^FM_TEST_(BEGIN|END)' "$tmp/parallel.out" | head -n 2 | awk '{print $1}' | paste -sd, -)
  [ "$parallel_shape" = FM_TEST_BEGIN,FM_TEST_BEGIN ] \
    || fail "plain --changed did not use bounded concurrent scheduling: $parallel_shape"

  (cd "$repo" && bin/fm-test-run.sh --changed --base HEAD --jobs 1 --json "$tmp/serial.json") \
    >"$tmp/serial.out" 2>"$tmp/serial.err" \
    || fail "explicit serial changed fixture run failed: $(cat "$tmp/serial.err")"
  serial_shape=$(grep -E '^FM_TEST_(BEGIN|END)' "$tmp/serial.out" | head -n 2 | awk '{print $1}' | paste -sd, -)
  [ "$serial_shape" = FM_TEST_BEGIN,FM_TEST_END ] \
    || fail "explicit --jobs 1 did not force serial execution: $serial_shape"
  expected_jobs=$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 1)
  case "$expected_jobs" in
    ''|*[!0-9]*) expected_jobs=1 ;;
  esac
  [ "$expected_jobs" -le 4 ] || expected_jobs=4
  [ "$expected_jobs" -ge 1 ] || expected_jobs=1
  python3 - "$tmp/parallel.json" "$tmp/serial.json" "$expected_jobs" <<'PY' \
    || fail "changed timing artifacts did not record their resolved worker counts"
import json, sys
automatic = json.load(open(sys.argv[1], encoding="utf-8"))
serial = json.load(open(sys.argv[2], encoding="utf-8"))
expected = int(sys.argv[3])
assert automatic["selection"].split(";")[-1] == f"jobs={expected}"
assert serial["selection"].split(";")[-1] == "jobs=1"
PY

  timeout_repo="$tmp/timeout-repo"
  timeout_script=tests/fm-calm-claude-mod.test.sh
  mkdir -p "$timeout_repo/bin" "$timeout_repo/tests"
  cp "$RUNNER" "$timeout_repo/bin/fm-test-run.sh"
  cp "$ROOT/bin/fm_test_slots.py" "$ROOT/bin/fm_test_selection.py" "$timeout_repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$ROOT/tests/fm-test-home.sh" "$timeout_repo/tests/"
  cat >"$timeout_repo/bin/fm-timeout-lib.sh" <<'SH'
fm_run_timed() {
  [ "$1" -eq 1500 ] || return 99
  return 124
}
SH
  cat >"$timeout_repo/$timeout_script" <<'SH'
#!/usr/bin/env bash
touch should-not-run
echo "not ok - automatic timeout helper was bypassed"
SH
  chmod +x "$timeout_repo/bin/fm-test-run.sh" "$timeout_repo/$timeout_script"
  git -C "$timeout_repo" init -q
  git -C "$timeout_repo" add .
  git -C "$timeout_repo" -c user.name=test -c user.email=test@example.invalid commit -qm baseline
  printf '\n' >>"$timeout_repo/$timeout_script"
  set +e
  (cd "$timeout_repo" && bin/fm-test-run.sh --changed --base HEAD) \
    >"$tmp/timeout.out" 2>"$tmp/timeout.err"
  rc=$?
  set -e
  [ "$rc" -eq 1 ] || fail "single-script automatic timeout must fail the run, got $rc"
  grep -Eq '^FM_TEST_END .+ tests/fm-calm-claude-mod\.test\.sh exit=124 ' "$tmp/timeout.out" \
    || fail "single unproven changed script did not receive the automatic timeout: $(cat "$tmp/timeout.out")"
  [ ! -e "$timeout_repo/should-not-run" ] || fail "automatic timeout helper did not own the single changed script"

  fm_test_remove_tree "$tmp"
  pass "changed defaults to bounded automatic scheduling with serial override"
}

test_windows_posix_mode_emulation_does_not_fail_parallel_runs() {
  local tmp repo fakebin real_stat out rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-windows-modes.XXXXXX")
  repo="$tmp/repo"
  fakebin="$tmp/fakebin"
  real_stat=$(command -v stat)
  init_changed_fixture_repo "$repo"
  mkdir -p "$fakebin"
  cat >"$fakebin/uname" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${FAKE_UNAME:-MINGW64_NT-10.0}"
SH
  cat >"$fakebin/stat" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -c ] && [ "${2:-}" = %a ]; then
  printf '%s\n' 755
  exit 0
fi
exec "$REAL_STAT" "$@"
SH
  chmod +x "$fakebin/uname" "$fakebin/stat"
  set +e
  out=$(cd "$repo" && PATH="$fakebin:$PATH" REAL_STAT="$real_stat" \
    bin/fm-test-run.sh --jobs 2 \
      tests/fm-cd-pretool-check.test.sh tests/fm-ask-user-authority.test.sh 2>&1)
  rc=$?
  set -e
  expect_code 0 "$rc" "native-Windows POSIX-mode emulation"
  assert_contains "$out" "FM_TEST_SUMMARY total=2 failed=0" \
    "Windows mode emulation did not complete both parallel scripts"

  set +e
  out=$(cd "$repo" && PATH="$fakebin:$PATH" REAL_STAT="$real_stat" FAKE_UNAME=CYGWIN_NT-10.0 \
    bin/fm-test-run.sh --jobs 2 \
      tests/fm-cd-pretool-check.test.sh tests/fm-ask-user-authority.test.sh 2>&1)
  rc=$?
  set -e
  expect_code 1 "$rc" "Cygwin POSIX-mode enforcement"
  assert_contains "$out" "isolation failure: worker root mode is 755, expected 0700" \
    "Cygwin mode enforcement did not reject a non-0700 worker root"
  fm_test_remove_tree "$tmp"
  pass "Windows emulation exempts only synthetic POSIX modes"
}

# A local verification round names the subjects it cares about. Exercise begin/end
# markers from real fixture processes to prove that a plain list of script paths
# gets bounded automatic scheduling, so verifying several subjects is one bounded concurrent run rather
# than a serial chain of separate `bash tests/X.test.sh` invocations.
test_script_list_uses_bounded_automatic_concurrency() {
  local tmp repo script parallel_shape serial_shape mixed_shape expected_jobs
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-script-list.XXXXXX")
  local -x FM_TEST_LOCK_DIR="$tmp" FM_TEST_HOST_LOCKED=0
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  # fm-cd-pretool-check and fm-pr-merge are individually proven isolated;
  # fm-spawn-worktree-settle is not, so it must still land in the serial tail.
  for script in fm-cd-pretool-check.test.sh fm-pr-merge.test.sh fm-spawn-worktree-settle.test.sh; do
    cat >"$repo/tests/$script" <<'SH'
#!/usr/bin/env bash
sleep 1
echo "ok - script-list concurrency fixture"
SH
    chmod +x "$repo/tests/$script"
  done

  (cd "$repo" && bin/fm-test-run.sh tests/fm-cd-pretool-check.test.sh tests/fm-pr-merge.test.sh \
      --json "$tmp/parallel.json") >"$tmp/parallel.out" 2>"$tmp/parallel.err" \
    || fail "default script-list run failed: $(cat "$tmp/parallel.err")"
  parallel_shape=$(grep -E '^FM_TEST_(BEGIN|END)' "$tmp/parallel.out" | head -n 2 | awk '{print $1}' | paste -sd, -)
  [ "$parallel_shape" = FM_TEST_BEGIN,FM_TEST_BEGIN ] \
    || fail "a plain script list did not use bounded concurrent scheduling: $parallel_shape"

  (cd "$repo" && bin/fm-test-run.sh tests/fm-cd-pretool-check.test.sh tests/fm-pr-merge.test.sh \
      --jobs 1 --json "$tmp/serial.json") >"$tmp/serial.out" 2>"$tmp/serial.err" \
    || fail "explicit serial script-list run failed: $(cat "$tmp/serial.err")"
  serial_shape=$(grep -E '^FM_TEST_(BEGIN|END)' "$tmp/serial.out" | head -n 2 | awk '{print $1}' | paste -sd, -)
  [ "$serial_shape" = FM_TEST_BEGIN,FM_TEST_END ] \
    || fail "explicit --jobs 1 did not force a serial script list: $serial_shape"

  # An unproven script in the list is scheduled around, never refused and never
  # run beside another script.
  (cd "$repo" && bin/fm-test-run.sh tests/fm-cd-pretool-check.test.sh tests/fm-pr-merge.test.sh \
      tests/fm-spawn-worktree-settle.test.sh) >"$tmp/mixed.out" 2>"$tmp/mixed.err" \
    || fail "mixed proven/unproven script list failed: $(cat "$tmp/mixed.err")"
  mixed_shape=$(grep -E '^FM_TEST_(BEGIN|END)' "$tmp/mixed.out" | awk '{print $1}' | paste -sd, -)
  [ "$mixed_shape" = FM_TEST_BEGIN,FM_TEST_BEGIN,FM_TEST_END,FM_TEST_END,FM_TEST_BEGIN,FM_TEST_END ] \
    || fail "an unproven script was not kept in the serial tail: $mixed_shape"

  expected_jobs=$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 1)
  case "$expected_jobs" in
    ''|*[!0-9]*) expected_jobs=1 ;;
  esac
  [ "$expected_jobs" -le 4 ] || expected_jobs=4
  [ "$expected_jobs" -ge 1 ] || expected_jobs=1
  python3 - "$tmp/parallel.json" "$tmp/serial.json" "$expected_jobs" <<'PYJSON' \
    || fail "script-list timing artifacts did not record their resolved worker counts"
import json, sys
automatic = json.load(open(sys.argv[1], encoding="utf-8"))
serial = json.load(open(sys.argv[2], encoding="utf-8"))
expected = int(sys.argv[3])
assert automatic["selection"].split(";")[-1] == f"jobs={expected}"
assert serial["selection"].split(";")[-1] == "jobs=1"
PYJSON

  (cd "$repo" && bin/fm-test-run.sh tests/fm-spawn-worktree-settle.test.sh) \
    >"$tmp/named.out" 2>"$tmp/named.err" \
    || fail "a named script unexpectedly required a timeout helper: $(cat "$tmp/named.err")"
  grep -Eq '^FM_TEST_END .+ tests/fm-spawn-worktree-settle\.test\.sh exit=0 ' "$tmp/named.out" \
    || fail "a named script did not run without an automatic bound: $(cat "$tmp/named.out")"

  fm_test_remove_tree "$tmp"
  pass "a plain script list defaults to bounded automatic concurrency without an automatic timeout"
}

test_family_proofs_run_in_separate_concurrent_phases() {
  local tmp repo script
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-family-phases.XXXXXX")
  local -x FM_TEST_LOCK_DIR="$tmp" FM_TEST_HOST_LOCKED=0
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  cp "$ROOT/bin/fm_test_slots.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$ROOT/tests/fm-test-home.sh" "$repo/tests/"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$repo/bin/fm-timeout-lib.sh"
  chmod +x "$repo/bin/fm-test-run.sh"
  for script in \
    fm-calm-claude-mod.test.sh fm-harness-precedence.test.sh \
    fm-pr-check-security.test.sh fm-teardown.test.sh; do
    cat >"$repo/tests/$script" <<'SH'
#!/usr/bin/env bash
sleep 1
echo "ok - family phase fixture"
SH
    chmod +x "$repo/tests/$script"
  done

  (cd "$repo" && bin/fm-test-run.sh \
      tests/fm-pr-check-security.test.sh tests/fm-calm-claude-mod.test.sh \
      tests/fm-teardown.test.sh tests/fm-harness-precedence.test.sh --jobs 4) \
    >"$tmp/out" 2>"$tmp/err" \
    || fail "cross-family phase fixture failed: $(cat "$tmp/err")"

  python3 - "$tmp/out" <<'PY' \
    || fail "family-proof scripts from different families overlapped: $(cat "$tmp/out")"
import re, sys
active = {}
overlap = {"pure-contract-unit": False, "pr-forge": False}
for line in open(sys.argv[1], encoding="utf-8"):
    if line.startswith("FM_TEST_BEGIN "):
        match = re.search(r" (tests/\S+) family=(\S+) ", line)
        assert match, line
        path, family = match.groups()
        assert not active or set(active.values()) == {family}, (active, line)
        active[path] = family
        if sum(value == family for value in active.values()) > 1:
            overlap[family] = True
    elif line.startswith("FM_TEST_END "):
        match = re.search(r" (tests/\S+) exit=", line)
        assert match and match.group(1) in active, (active, line)
        del active[match.group(1)]
assert not active, active
assert all(overlap.values()), overlap
PY

  fm_test_remove_tree "$tmp"
  pass "family proofs run concurrently only within separate family phases"
}

test_empty_selection_emits_summary() {
  local tmp repo out json rc fake_bin real_git
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-empty.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  printf '/ignored-output\n' >"$repo/.gitignore"
  out=$(cd "$repo" && bin/fm-test-run.sh --changed --base HEAD --json "$tmp/artifacts/timing.json" 2>"$tmp/err") \
    || fail "empty valid changed selection must pass"
  printf '%s\n' "$out" | grep -Eq \
    '^FM_TEST_SUMMARY total=0 failed=0 skipped_gate=0 duration_ms=[0-9]+$' \
    || fail "empty selection summary is missing or malformed: $out"
  json="$tmp/artifacts/timing.json"
  python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
assert doc["summary"]["total"] == 0
assert doc["summary"]["failed"] == 0
assert doc["summary"]["skipped_gate"] == 0
assert doc["summary"]["duration_ms"] >= 0
assert doc["scripts"] == []
assert doc["families"] == []
' "$json" || { fm_test_remove_tree "$tmp"; fail "empty selection JSON summary is wrong"; }
  fake_bin="$tmp/fake-bin"
  real_git=$(command -v git)
  mkdir -p "$fake_bin"
  cat >"$fake_bin/git" <<'SH'
#!/usr/bin/env bash
if [ ! -e "$SLOW_GIT_MARKER" ]; then
  : >"$SLOW_GIT_MARKER"
  sleep 1
fi
exec "$REAL_GIT" "$@"
SH
  chmod +x "$fake_bin/git"
  set +e
  (cd "$repo" && PATH="$fake_bin:$PATH" REAL_GIT="$real_git" SLOW_GIT_MARKER="$tmp/slow-git" \
    bin/fm-test-run.sh --changed --base HEAD --max-wall-ms 100) \
    >"$tmp/slow-selection.out" 2>"$tmp/slow-selection.err"
  rc=$?
  set -e
  [ "$rc" -eq 1 ] || fail "an empty run past its budget must fail normally, got $rc"
  grep -Eq '^FM_TEST_SUMMARY total=0 failed=0 skipped_gate=0 duration_ms=[0-9]+$' "$tmp/slow-selection.out" \
    || fail "over-budget empty selection omitted its summary"
  grep -Eq '^FM_TEST_BUDGET max_wall_ms=100 duration_ms=[0-9]+$' "$tmp/slow-selection.out" \
    || fail "over-budget empty selection omitted its budget result"
  [ -e "$tmp/slow-git" ] || fail "the slow selection fixture did not run"
  set +e
  (cd "$repo" && bin/fm-test-run.sh --changed --base HEAD --max-wall-ms nope) \
    >"$tmp/bad-budget.out" 2>"$tmp/bad-budget.err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "malformed budget on an empty selection must be refused, got $rc"
  set +e
  (cd "$repo" && bin/fm-test-run.sh --changed --base HEAD --per-script-timeout-secs nope) \
    >"$tmp/bad-timeout.out" 2>"$tmp/bad-timeout.err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "malformed timeout on an empty selection must be refused, got $rc"
  fm_test_remove_tree "$tmp"
  pass "empty changed selection emits deterministic text and JSON summaries"
}

test_timing_markers_and_json() {
  local tmp fixture out json begin_n end_n summary
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-timing.XXXXXX")
  fixture="$tmp/ok.test.sh"
  out="$tmp/out.txt"
  json="$tmp/timing.json"
  mkdir "$tmp/tools"
  printf '%s\n' '#!/bin/sh' 'echo 4' > "$tmp/tools/getconf"
  chmod +x "$tmp/tools/getconf"
  [ "$(PATH="$tmp/tools:$PATH" FM_RECEIVER_RESERVE='' "$RUNNER" --host-test-slots)" = 2 ] ||
    fail 'a normal four-CPU receiver lost a slot'
  [ "$(PATH="$tmp/tools:$PATH" FM_RECEIVER_RESERVE=half "$RUNNER" --host-test-slots)" = 1 ] ||
    fail 'the receiver counted desktop CPUs as test slots'
  [ "$(PATH="$tmp/tools:$PATH" FM_RECEIVER_RESERVE=one "$RUNNER" --host-test-slots)" = 1 ] ||
    fail 'a receiver with three available CPUs admitted two competing tests'
  cat >"$fixture" <<'SH'
#!/usr/bin/env bash
echo "ok - fixture"
exit 0
SH
  chmod +x "$fixture"
  "$RUNNER" --json "$json" "$fixture" >"$out" 2>"$tmp/err.txt" \
    || { fm_test_remove_tree "$tmp"; fail "runner should pass on a green fixture"; }
  begin_n=$(grep -c '^FM_TEST_BEGIN ' "$out" || true)
  end_n=$(grep -c '^FM_TEST_END ' "$out" || true)
  [ "$begin_n" -eq 1 ] || fail "expected one FM_TEST_BEGIN, got $begin_n"
  [ "$end_n" -eq 1 ] || fail "expected one FM_TEST_END, got $end_n"
  grep -Eq '^FM_TEST_BEGIN .+ family=unclassified expected_gate_skip=none$' "$out" \
    || fail "BEGIN line missing family/expected_gate_skip: $(grep '^FM_TEST_BEGIN' "$out")"
  grep -Eq '^FM_TEST_END .+ exit=0 duration_ms=[0-9]+ gate_skip=false$' "$out" \
    || fail "END line missing exit/duration/gate_skip: $(grep '^FM_TEST_END' "$out")"
  summary=$(grep '^FM_TEST_SUMMARY ' "$out" || true)
  assert_contains "$summary" "total=1" "summary total"
  assert_contains "$summary" "failed=0" "summary failed"
  assert_contains "$summary" "skipped_gate=0" "summary skipped_gate"
  grep -q '^FM_TEST_SLOWEST rank=1 ' "$out" \
    || fail "expected FM_TEST_SLOWEST rank=1"
  [ -f "$json" ] || fail "JSON timing artifact was not written"
  python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$json" \
    || fail "JSON timing artifact is not valid JSON"
  python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
assert "scripts" in doc and len(doc["scripts"]) == 1, doc
assert doc["scripts"][0]["exit"] == 0
assert doc["scripts"][0]["gate_skip"] is False
assert doc["summary"]["total"] == 1
assert doc["summary"]["failed"] == 0
assert "duration_ms" in doc["scripts"][0]
assert "family" in doc["scripts"][0]
phases = doc["scripts"][0]["timing"]
assert phases["route"] == "local", phases
assert phases["elapsed_ms"] == phases["before_start_ms"] + phases["run_ms"], phases
assert 0 <= phases["host_slot_ms"] <= phases["before_start_ms"], phases
assert phases["run_ms"] >= 0, phases
' "$json" || { fm_test_remove_tree "$tmp"; fail "JSON timing artifact missing required fields"; }
  fm_test_remove_tree "$tmp"
  pass "timing markers and JSON artifact are valid"
}

if [ "${FM_TEST_ONLY:-}" = test_timing_markers_and_json ]; then
  unset FM_TEST_ONLY
  test_timing_markers_and_json
  exit $?
fi

test_not_ok_propagates() {
  local tmp rc
  tmp=$(fm_test_tmproot fm-test-not-ok)
  cat >"$tmp/suite.sh" <<'SH'
#!/usr/bin/env bash
printf 'not ok - deliberate failure\n'
exit 0
SH
  set +e
  "$RUNNER" "$tmp/suite.sh" >"$tmp/out" 2>&1
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "runner accepted a not ok line with exit zero"
  grep -q 'FM_TEST_SUMMARY total=1 failed=1' "$tmp/out" || fail "runner did not count the failure"
  set +e
  bash -c '. "$1"; (fail deliberate); true' _ "$ROOT/tests/lib.sh" >"$tmp/direct" 2>&1
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "subshell assertion left the suite successful"
  grep -q '^not ok - deliberate$' "$tmp/direct" || fail "subshell assertion did not execute"
  set +e
  bash -c '. "$1"; target=$2; cleanup() { touch "$target"; exit 0; }; (fm_test_fail deliberate cleanup); true' _ \
    "$ROOT/tests/reporter.sh" "$tmp/cleaned" >"$tmp/standalone" 2>&1
  rc=$?
  set -e
  [ "$rc" -ne 0 ] && [ -e "$tmp/cleaned" ] || fail "standalone reporter lost failure or cleanup"
  grep -q '^not ok - deliberate$' "$tmp/standalone" || fail "standalone assertion did not execute"
  pass "not ok fails both the suite and the runner"
}

test_aggregate_exit_behavior() {
  local tmp pass_f fail_f rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-agg.XXXXXX")
  pass_f="$tmp/pass.test.sh"
  fail_f="$tmp/fail.test.sh"
  cat >"$pass_f" <<'SH'
#!/usr/bin/env bash
echo "ok - pass"
exit 0
SH
  cat >"$fail_f" <<'SH'
#!/usr/bin/env bash
echo "not ok - fail"
exit 1
SH
  chmod +x "$pass_f" "$fail_f"
  set +e
  "$RUNNER" "$pass_f" "$fail_f" >"$tmp/out.txt" 2>"$tmp/err.txt"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "aggregate exit must be non-zero when any script fails"
  grep -q 'FM_TEST_SUMMARY total=2 failed=1' "$tmp/out.txt" \
    || fail "summary should report total=2 failed=1: $(grep FM_TEST_SUMMARY "$tmp/out.txt")"
  # All-green stays 0.
  set +e
  "$RUNNER" "$pass_f" >"$tmp/out2.txt" 2>"$tmp/err2.txt"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || { fm_test_remove_tree "$tmp"; fail "aggregate exit must be 0 when every script passes"; }
  fm_test_remove_tree "$tmp"
  pass "aggregate exit reflects any script failure"
}

test_gate_skip_accounting() {
  local tmp skip_f out json
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-skip.XXXXXX")
  skip_f="$tmp/skip.test.sh"
  out="$tmp/out.txt"
  json="$tmp/timing.json"
  cat >"$skip_f" <<'SH'
#!/usr/bin/env bash
echo "skip: herdr not found"
exit 0
SH
  chmod +x "$skip_f"
  "$RUNNER" --json "$json" "$skip_f" >"$out" 2>"$tmp/err.txt" \
    || fail "gate-skip fixture must exit 0 from the runner"
  grep -Eq '^FM_TEST_END .+ exit=0 duration_ms=[0-9]+ gate_skip=true$' "$out" \
    || fail "END must mark gate_skip=true: $(grep '^FM_TEST_END' "$out")"
  grep -q 'FM_TEST_SUMMARY total=1 failed=0 skipped_gate=1' "$out" \
    || fail "summary must count skipped_gate=1: $(grep FM_TEST_SUMMARY "$out")"
  python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
assert doc["scripts"][0]["gate_skip"] is True
assert doc["summary"]["skipped_gate"] == 1
assert doc["summary"]["failed"] == 0
' "$json" || { fm_test_remove_tree "$tmp"; fail "JSON gate_skip accounting is wrong"; }
  fm_test_remove_tree "$tmp"
  pass "gate-skip accounting is honest and non-failing"
}

test_gate_skip_reason_is_recorded() {
  local tmp skip_f out json
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-skipreason.XXXXXX")
  skip_f="$tmp/skip.test.sh"
  out="$tmp/out.txt"
  json="$tmp/timing.json"
  cat >"$skip_f" <<'SH'
#!/usr/bin/env bash
echo "firstmate governor: lab waiting (CPU budget in use)" >&2
echo "skip: live: fmnosuchharness absent"
exit 0
SH
  chmod +x "$skip_f"
  # The governor emits FM_TEST_BEGIN from inside the captured stream, and
  # can emit a wait before that. Neither is a verdict from the test.
  cat > "$tmp/sample.json" <<'JSON'
{"hardware":{"cores":4,"memory":8589934592,"swap":0},"sample":{"outside":0,"runnable":0.5,"available":4294967296,"swapin":0,"psi_some":null,"psi_full":null,"pressure_level":1}}
JSON
  FM_USAGE_PROFILE=occasional FM_GOVERNOR_DIR="$tmp/governor" FM_GOVERNOR_FIXTURE="$tmp/sample.json" \
    FM_TEST_REMOTE=0 "$RUNNER" --json "$json" "$skip_f" >"$out" 2>"$tmp/err.txt" \
    || fail "a capability skip must still exit 0 from the runner"
  assert_grep 'FM_TEST_BEGIN ' "$out" 'the admission fixture never started'
  grep -q 'live: fmnosuchharness absent' "$tmp/err.txt" \
    || fail "the runner log must name what this host could not exercise: $(cat "$tmp/err.txt")"
  python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
record = doc["scripts"][0]
assert record["gate_skip"] is True, record
assert record["gate_skip_reason"] == "live: fmnosuchharness absent", record
assert doc["summary"]["skipped_gate"] == 1, doc["summary"]
' "$json" || { fm_test_remove_tree "$tmp"; fail "the timing artifact must carry the skip reason"; }
  fm_test_remove_tree "$tmp"
  pass "a gate skip records why it skipped"
}

if [ "${FM_TEST_ONLY:-}" = test_gate_skip_reason_is_recorded ]; then
  test_gate_skip_reason_is_recorded
  exit $?
fi

test_a_run_that_ran_records_no_skip_reason() {
  local tmp ran_f json
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-ranreason.XXXXXX")
  ran_f="$tmp/ran.test.sh"
  json="$tmp/timing.json"
  cat >"$ran_f" <<'SH'
#!/usr/bin/env bash
echo "ok - ran"
echo "skip: a later line must not hide work that already ran"
exit 0
SH
  chmod +x "$ran_f"
  "$RUNNER" --json "$json" "$ran_f" >"$tmp/out.txt" 2>&1 \
    || fail "a passing fixture must exit 0 from the runner"
  python3 -c '
import json, sys
doc = json.load(open(sys.argv[1]))
record = doc["scripts"][0]
assert record["gate_skip"] is False, record
assert record["gate_skip_reason"] == "", record
' "$json" || { fm_test_remove_tree "$tmp"; fail "a script that ran must carry an empty skip reason"; }
  fm_test_remove_tree "$tmp"
  pass "a script that actually ran records no skip reason"
}

test_live_guards_expect_a_capability_skip_class() {
  # Use private locks so another lane cannot make this case wait on a real
  # session. Force the wait notice too: it precedes the guard's own skip line.
  python3 - "$RUNNER" <<'PYTEST' || fail "the live guard record is wrong"
import fcntl
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

with tempfile.TemporaryDirectory() as tmp:
    lab = Path(tmp)
    env = dict(os.environ, FM_LIVE="0", FM_HEAVY_LOCK_DIR=tmp, FM_TEST_LOCK_DIR=tmp)
    for key in ("FM_COMPOSER_MATRIX_LIVE", "FM_HEAVY_HOST_LOCKED", "FM_HEAVY_SKIP_HOST_LOCK",
                "FM_TEST_HOST_LOCKED", "FM_TEST_SKIP_HOST_LOCK"):
        env.pop(key, None)
    for contended in (False, True):
        artifact = lab / "timing.json"
        fd = os.open(lab / f"firstmate-heavy-{os.getuid()}.lock", os.O_CREAT | os.O_RDWR, 0o600)
        if contended:
            fcntl.flock(fd, fcntl.LOCK_EX)
            os.ftruncate(fd, 0)
            os.write(fd, str(os.getpid()).encode())
        with (lab / "output").open("w") as output:
            proc = subprocess.Popen(["bash", sys.argv[1], "--json", str(artifact),
                                     "tests/fm-composer-matrix-live-e2e.test.sh"],
                                    stdout=output, stderr=output, env=env)
            try:
                if contended:
                    for _ in range(400):
                        if "waiting for heavy session" in (lab / "output").read_text():
                            break
                        assert proc.poll() is None, "guard exited before the private lock wait"
                        time.sleep(0.05)
                    else:
                        raise AssertionError("no heavy-lock wait notice")
                    fcntl.flock(fd, fcntl.LOCK_UN)
                assert proc.wait(timeout=120) == 0
            finally:
                os.close(fd)
                if proc.poll() is None:
                    proc.terminate()
                    proc.wait(timeout=10)
        doc = json.loads(artifact.read_text())
        record = doc["scripts"][0]
        assert record["exit"] == 0, record
        assert record["expected_gate_skip"] == "live-capability", record
        assert record["gate_skip"] is True, record
        assert record["gate_skip_reason"] == "live: disabled by FM_LIVE=0", record
        assert doc["summary"]["skipped_gate"] == 1, doc
PYTEST
  pass "live guards are recorded as a capability class, not a bare env opt-in"
}

test_fail_on_gate_skip_token() {
  local tmp skip_f out rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-fail-skip.XXXXXX")
  skip_f="$tmp/skip.test.sh"
  out="$tmp/out.txt"
  cat >"$skip_f" <<'SH'
#!/usr/bin/env bash
echo "skip: herdr not found"
exit 0
SH
  chmod +x "$skip_f"
  set +e
  "$RUNNER" --fail-on-gate-skip 'herdr not found' "$skip_f" >"$out" 2>"$tmp/err.txt"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "fail-on-gate-skip must make herdr-not-found a hard failure"
  grep -q 'FM_TEST_SUMMARY total=1 failed=1' "$out" \
    || fail "summary must report failed=1 under fail-on-gate-skip: $(grep FM_TEST_SUMMARY "$out")"
  grep -q 'required gate skip token' "$tmp/err.txt" \
    || fail "runner must log the required gate skip token"
  fm_test_remove_tree "$tmp"
  pass "fail-on-gate-skip converts herdr-not-found into a hard failure"
}

test_live_zero_excludes_real_herdr() {
  local tmp repo listed script
  tmp=$(fm_test_tmproot fm-test-run-live-zero)
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  script=tests/fm-backend-herdr-smoke.test.sh
  printf '\n' >>"$repo/$script"
  listed=$(cd "$repo" && FM_LIVE=0 bin/fm-test-run.sh --list --changed --base HEAD)
  [ -z "$listed" ] || fail "FM_LIVE=0 selected a changed real-herdr test: $listed"
  for selection in all family scripts; do
    case "$selection" in
      all) set -- --all ;;
      family) set -- --family real-herdr-gated ;;
      scripts) set -- "$script" ;;
    esac
    listed=$(cd "$repo" && FM_LIVE=0 bin/fm-test-run.sh --list "$@")
    case "$listed" in *"$script"*) fail "FM_LIVE=0 selected real-herdr in $selection" ;; esac
  done
  listed=$(cd "$repo" && FM_LIVE=1 bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "$script" "FM_LIVE=1 retains the real-herdr selection"
  pass "FM_LIVE=0 excludes real-herdr tests from every selection"
}

test_exclude_family() {
  local listed
  listed=$(FM_LIVE=1 "$RUNNER" --list --all --exclude-family real-herdr-gated)
  printf '%s\n' "$listed" | grep -Fq 'tests/fm-backend-herdr-smoke.test.sh' \
    && fail "exclude-family real-herdr-gated left a real-herdr script"
  printf '%s\n' "$listed" | grep -Fq 'tests/fm-lint.test.sh' \
    || fail "exclude-family must retain pure-contract-unit scripts"
  # Explicit family mode still works; exclude of a different family is a no-op.
  listed=$(FM_LIVE=1 "$RUNNER" --list --family real-herdr-gated)
  printf '%s\n' "$listed" | grep -Fq 'tests/fm-backend-herdr-smoke.test.sh' \
    || fail "family real-herdr-gated must list smoke test"
  pass "exclude-family drops the named primary family after selection"
}

test_list_scheduled_proven_isolated_uses_serial_weights() {
  local tmp
  tmp=$(fm_test_tmproot fm-test-run-proven-schedule)
  "$RUNNER" --list --proven-isolated | LC_ALL=C sort >"$tmp/expected"
  "$RUNNER" --list-scheduled --proven-isolated >"$tmp/actual" \
    || fail "--list-scheduled --proven-isolated failed"
  cmp -s "$tmp/expected" "$tmp/actual" \
    || fail "proven-isolated scheduling must break serial-default ties by path"
  pass "proven-isolated scheduling ignores parallel hints"
}

test_list_scheduled_non_lane_selections_use_serial_weights() {
  local tmp repo script selection
  local -a scripts=(
    tests/fm-operational-input.test.sh
    tests/fm-lint.test.sh
    tests/fm-captain-hold-lifecycle.test.sh
    tests/fm-brief.test.sh
  )
  tmp=$(fm_test_tmproot fm-test-run-non-lane-schedule)
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$ROOT/bin/fm_test_slots.py" "$ROOT/bin/fm_test_selection.py" "$repo/bin/"
  for script in "${scripts[@]}"; do
    printf '#!/usr/bin/env bash\nexit 0\n' >"$repo/$script"
    chmod +x "$repo/$script"
  done
  git -C "$repo" init -q
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm baseline
  for script in "${scripts[@]}"; do
    printf '\n' >>"$repo/$script"
  done
  printf '%s\n' \
    tests/fm-brief.test.sh \
    tests/fm-captain-hold-lifecycle.test.sh \
    tests/fm-lint.test.sh \
    tests/fm-operational-input.test.sh >"$tmp/expected"
  for selection in family all changed scripts; do
    case "$selection" in
      family) set -- --family pure-contract-unit ;;
      all) set -- --all ;;
      changed) set -- --changed --base HEAD ;;
      scripts) set -- "${scripts[@]}" ;;
    esac
    "$repo/bin/fm-test-run.sh" --list-scheduled "$@" >"$tmp/actual" \
      || fail "--list-scheduled $selection failed"
    cmp -s "$tmp/expected" "$tmp/actual" \
      || fail "$selection scheduling must use serial hints and path-ordered default ties"
  done
  pass "family, all, changed, and script selections ignore parallel hints"
}

# One current-inventory run proves the full partition and reports its weights.
# The guard itself checks each serial shard, its union and duplicate membership;
# the fixture cases below cover packing boundaries and scheduler behavior.
test_portable_shard_contract() {
  local out max imbalance unhinted serial budget lane lanes shards shard listed first cap herdr
  out=$("$RUNNER" --check-coverage) || fail "coverage guard failed: $out"
  assert_contains "$out" "FM_TEST_COVERAGE ok" "coverage guard success marker"
  unhinted=$(printf '%s\n' "$out" | sed -n 's/.*parallel_unhinted=\([0-9]*\).*/\1/p')
  max=$(printf '%s\n' "$out" | sed -n 's/.*parallel_max_ms=\([0-9]*\).*/\1/p')
  imbalance=$(printf '%s\n' "$out" | sed -n 's/.*parallel_imbalance_ms=\([0-9]*\).*/\1/p')
  [ -n "$unhinted" ] && [ -n "$max" ] && [ -n "$imbalance" ] \
    || fail "coverage guard must report parallel_unhinted, parallel_max_ms, parallel_imbalance_ms: $out"
  [ "$unhinted" = "0" ] \
    || fail "$unhinted proven-isolated scripts have no measured parallel hint, so the lanes are packed on a guess"
  [ "$max" -gt 0 ] || fail "parallel_max_ms must be a positive packed duration, got $max"
  # 5% of the worst lane: wide enough that one script's growth does not trip it,
  # narrow enough that a lopsided partition cannot call itself balanced.
  [ "$((imbalance * 20))" -le "$max" ] \
    || fail "parallel lanes differ by ${imbalance}ms against a ${max}ms worst lane, more than 5%"
  pass "portable parallel lanes are fully hinted and packed within 5% of each other"
  assert_contains "$out" "serial_unhinted=" "coverage guard must report the unmeasured serial share"
  serial=$(printf '%s\n' "$out" | sed -n 's/.*[^_]serial=\([0-9][0-9]*\).*/\1/p')
  unhinted=$(printf '%s\n' "$out" | sed -n 's/.*serial_unhinted=\([0-9][0-9]*\).*/\1/p')
  [ -n "$serial" ] && [ -n "$unhinted" ] \
    || fail "coverage summary must carry numeric serial counts: $out"
  [ "$serial" -gt 0 ] || fail "portable serial lane must be non-empty, got $serial"
  [ "$unhinted" -le "$serial" ] \
    || fail "unmeasured count $unhinted exceeds the serial lane size $serial"
  # Report the packing estimate separately from the execution bounds.
  max=$(printf '%s\n' "$out" | sed -n 's/.*serial_max_ms=\([0-9][0-9]*\).*/\1/p')
  budget=$(printf '%s\n' "$out" | sed -n 's/.*serial_budget_ms=\([0-9][0-9]*\).*/\1/p')
  [ -n "$max" ] && [ -n "$budget" ] \
    || fail "coverage summary must carry serial packing and budget: $out"
  [ "$budget" -eq 1200000 ] || fail "packing must leave ten minutes of the normal CI tier"
  [ "$max" -gt 0 ] || fail "modeled serial weight must be positive"
  pass "coverage guard reports serial estimates and verifies the complete partition"

  for lane in portable-parallel-1 portable-parallel-2; do
    [ "$("$RUNNER" --list --lane "$lane")" = "$("$RUNNER" --list-scheduled --lane "$lane")" ] \
      || fail "$lane membership must be stored longest-measured-first"
  done
  # This is a read-only listing, even when ordinary runs exclude live tests.
  herdr=$(FM_LIVE=1 "$RUNNER" --list --family real-herdr-gated)
  assert_contains "$herdr" 'tests/fm-backend-herdr-smoke.test.sh' \
    "the real Herdr smoke must belong to its gated family"

  lanes=$("$RUNNER" --list-lanes)
  shards=$(printf '%s\n' "$lanes" | grep -c '^portable-serial-[0-9]*of[0-9]*$')
  [ "$shards" -ge 2 ] || fail "expected at least two serial shards"
  printf '%s\n' "$lanes" | grep -q "^portable-serial-1of${shards}\$" \
    || fail "serial lane names must carry their shard count"
  first=$("$RUNNER" --list --lane "portable-serial-1of$shards")
  [ "$first" = "$("$RUNNER" --list --lane "portable-serial-1of$shards")" ] \
    || fail "serial shard assignment is not deterministic"
  cap=$((serial * 6 / 10))
  shard=1
  while [ "$shard" -le "$shards" ]; do
    if [ "$shard" -eq 1 ]; then
      listed=$first
    else
      listed=$("$RUNNER" --list --lane "portable-serial-${shard}of$shards")
    fi
    [ -n "$listed" ] || fail "serial shard $shard is empty"
    listed=$(printf '%s\n' "$listed" | wc -l | tr -d ' ')
    [ "$listed" -le "$cap" ] \
      || fail "serial shard $shard holds $listed of $serial scripts, above 60%"
    shard=$((shard + 1))
  done
  pass "parallel order, gated smoke membership, deterministic serial shards and the 60% count bound hold"
}

test_portable_serial_shard_lane_refusals() {
  local tmp count rc other
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-shard-lane.XXXXXX")
  count=$("$RUNNER" --list-lanes | grep -c '^portable-serial-[0-9]*of[0-9]*$')
  other=$((count + 1))

  # A lane built for a different shard count must refuse rather than run a
  # partial suite: this is what keeps a CI matrix from silently dropping tests.
  set +e
  "$RUNNER" --list --lane "portable-serial-1of${other}" >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "mismatched shard count must refuse (exit 2), got $rc"
  [ ! -s "$tmp/out" ] || fail "mismatched shard count must not list tests"
  grep -Fq "configured for $count" "$tmp/err" \
    || fail "mismatch refusal must name the configured count: $(cat "$tmp/err")"

  set +e
  "$RUNNER" --list --lane "portable-serial-$((count + 1))of${count}" >"$tmp/out2" 2>"$tmp/err2"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "out-of-range shard index must refuse (exit 2), got $rc"
  grep -Fq "outside 1..$count" "$tmp/err2" \
    || fail "range refusal message missing: $(cat "$tmp/err2")"

  set +e
  "$RUNNER" --list --lane portable-serial-1 >"$tmp/out3" 2>"$tmp/err3"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "shard lane without a count must refuse (exit 2), got $rc"
  fm_test_remove_tree "$tmp"
  pass "portable serial shard lanes refuse mismatched, out-of-range, and countless names"
}

test_jobs_requires_proven_isolated() {
  local tmp rc shard_lane
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-jobs.XXXXXX")
  set +e
  "$RUNNER" --jobs 2 --lane portable-serial >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "--jobs with portable-serial must refuse (exit 2), got $rc"
  grep -Fq 'portable serial lanes stay serial' "$tmp/err" \
    || fail "--jobs refusal message missing: $(cat "$tmp/err")"
  set +e
  "$RUNNER" --jobs 2 tests/fm-afk-inject-e2e.test.sh >"$tmp/out2" 2>"$tmp/err2"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "--jobs on a family with no recorded proof must refuse, got $rc"
  # Sharding across runners never relaxes the serial rule inside one shard.
  shard_lane=$("$RUNNER" --list-lanes | grep -m1 '^portable-serial-[0-9]*of[0-9]*$')
  set +e
  "$RUNNER" --jobs 2 --lane "$shard_lane" >"$tmp/out3" 2>"$tmp/err3"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "--jobs with a portable serial shard must refuse, got $rc"
  grep -Fq 'portable serial lanes stay serial' "$tmp/err3" \
    || fail "shard --jobs refusal message missing: $(cat "$tmp/err3")"
  fm_test_remove_tree "$tmp"
  pass "--jobs refuses non-proven / stateful selections"
}

# The complement of the refusal above: a family carrying a recorded concurrent
# proof is admitted and actually scheduled, so the admission rule is two-sided
# rather than a blanket refusal that happens to pass its negative cases.
test_jobs_admits_a_concurrent_safe_family() {
  local tmp repo runner rc external script
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-jobs-admit.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  runner="$repo/bin/fm-test-run.sh"
  # The runner still exercises real process admission; the named fixture
  # scripts avoid rerunning the subjects' entire behavior suites.
  for script in fm-supervision-events.test.sh fm-session-lock-ancestry.test.sh; do
    printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/tests/$script"
    chmod +x "$repo/tests/$script"
  done
  set +e
  "$runner" --jobs 2 \
    tests/fm-supervision-events.test.sh tests/fm-session-lock-ancestry.test.sh \
    >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "--jobs on a proven family must be admitted, got $rc: $(cat "$tmp/err") $(cat "$tmp/out")"
  grep -Fq 'FM_TEST_SUMMARY total=2 failed=0' "$tmp/out" \
    || fail "the admitted concurrent run did not report both scripts green: $(cat "$tmp/out")"

  set +e
  "$runner" --jobs 5 tests/fm-session-lock-ancestry.test.sh \
    >"$tmp/over-cap.out" 2>"$tmp/over-cap.err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "a family run above its proven four-worker cap must be refused, got $rc"

  external="$tmp/fm-session-lock-ancestry.test.sh"
  printf '#!/usr/bin/env bash\necho "ok - colliding external fixture"\n' >"$external"
  chmod +x "$external"
  set +e
  "$runner" --jobs 2 "$external" >"$tmp/external.out" 2>"$tmp/external.err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] \
    || fail "an external script colliding with a proven family member must be refused, got $rc"
  mkdir -p "$repo/tests/nested"
  cp "$repo/tests/fm-session-lock-ancestry.test.sh" "$repo/tests/nested/fm-session-lock-ancestry.test.sh"
  set +e
  "$runner" --jobs 2 tests/nested/fm-session-lock-ancestry.test.sh >"$tmp/nested.out" 2>"$tmp/nested.err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "a nested path colliding with a proven member must be refused, got $rc"
  fm_test_remove_tree "$tmp"
  pass "--jobs admits and schedules a family with a recorded concurrent proof"
}

# The residual `standalone` family carries a concurrent proof, but the `*)`
# catch-all it was split out of must not: a test nobody has classified yet is
# exactly the one with no proof, so it has to stay serial rather than inherit
# concurrency from the family map's default arm.
test_unmapped_new_test_never_inherits_family_concurrency() {
  local tmp repo rc script
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-unmapped.XXXXXX")
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$ROOT/bin/fm_test_slots.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$ROOT/tests/fm-test-home.sh" "$repo/tests/"
  chmod +x "$repo/bin/fm-test-run.sh"
  # Two members of the proven residual family, plus a test basename the family
  # map has never seen - the shape of any test added tomorrow.
  for script in fm-procevent.test.sh fm-quota-choose.test.sh fm-zz-unmapped-fixture.test.sh; do
    printf '#!/usr/bin/env bash\necho "ok - %s fixture"\n' "$script" >"$repo/tests/$script"
    chmod +x "$repo/tests/$script"
  done

  set +e
  (cd "$repo" && bin/fm-test-run.sh --jobs 2 \
    tests/fm-procevent.test.sh tests/fm-quota-choose.test.sh) \
    >"$tmp/family.out" 2>"$tmp/family.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] \
    || fail "two members of the proven residual family must be admitted, got $rc: $(cat "$tmp/family.err")"
  grep -Fq 'FM_TEST_SUMMARY total=2 failed=0' "$tmp/family.out" \
    || fail "the admitted residual-family run did not report both scripts green: $(cat "$tmp/family.out")"

  set +e
  (cd "$repo" && bin/fm-test-run.sh --jobs 2 \
    tests/fm-procevent.test.sh tests/fm-zz-unmapped-fixture.test.sh) \
    >"$tmp/unmapped.out" 2>"$tmp/unmapped.err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] \
    || fail "an unclassified new test must not be admitted under --jobs, got $rc: $(cat "$tmp/unmapped.out")"
  grep -Fq 'fm-zz-unmapped-fixture.test.sh' "$tmp/unmapped.err" \
    || fail "the refusal did not name the unclassified script: $(cat "$tmp/unmapped.err")"

  # It is only concurrency that is refused: the same script still runs serially.
  set +e
  (cd "$repo" && bin/fm-test-run.sh tests/fm-zz-unmapped-fixture.test.sh) \
    >"$tmp/serial.out" 2>"$tmp/serial.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] \
    || fail "an unclassified test must still run serially, got $rc: $(cat "$tmp/serial.err")"
  grep -Eq '^FM_TEST_BEGIN .+ family=unclassified expected_gate_skip=none$' "$tmp/serial.out" \
    || fail "the unmapped fixture did not land in the catch-all family: $(cat "$tmp/serial.out")"
  fm_test_remove_tree "$tmp"
  pass "an unclassified new test stays serial while the proven residual family runs concurrently"
}

test_changed_shared_fixture_selects_its_readers() {
  local tmp repo listed rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-fixture.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"

  printf '\n' >>"$repo/tests/shared-probe-fixture.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-pr-merge.test.sh" \
    "shared test fixture selects its pr-forge reader"
  assert_contains "$listed" "tests/fm-secondmate-safety.test.sh" \
    "shared test fixture selects its secondmate reader"
  case "$listed" in
    *fm-spawn-worktree-settle.test.sh*)
      fail "shared test fixture selection widened past its readers: $listed" ;;
  esac
  git -C "$repo" add tests/shared-probe-fixture.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm fixture-change

  printf '\n' >>"$repo/tests/unread-thing.sh"
  set +e
  (cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "an unread tests/ path must still fail with exit 2, got $rc"
  grep -Fq 'no changed-test mapping for source path: tests/unread-thing.sh' "$tmp/err" \
    || fail "the refusal did not name the unread tests/ path: $(cat "$tmp/err")"
  git -C "$repo" checkout -q -- tests/unread-thing.sh

  # A nested tests/fixtures/<dir>/<name>-fixture.sh still reaches the
  # directory-scan arm rather than the top-level fixture arm's basename scan.
  printf '\n' >>"$repo/tests/fixtures/demo/demo-fixture.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-spawn-worktree-settle.test.sh" \
    "a nested fixture selects the suite that reads its directory"

  fm_test_remove_tree "$tmp"
  pass "a changed shared test fixture selects its readers while an unread tests/ path still refuses"
}

# Workers are handed scripts in order, so the slowest script is queued first
# and has the earliest chance to take a host slot.
test_concurrent_runs_are_ordered_longest_first() {
  local tmp repo runner first script rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-order.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  runner="$repo/bin/fm-test-run.sh"
  for script in fm-session-lock-ancestry.test.sh fm-task-inbox.test.sh; do
    printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/tests/$script"
    chmod +x "$repo/tests/$script"
  done
  # The real scheduler reads its normal hints for these fixture names.
  set +e
  "$runner" --jobs 2 \
    tests/fm-session-lock-ancestry.test.sh tests/fm-task-inbox.test.sh \
    >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "concurrent ordering fixture failed: $(cat "$tmp/err")"
  first=$(grep -m1 '^FM_TEST_QUEUE' "$tmp/out" | awk '{print $3}')
  [ "$first" = tests/fm-task-inbox.test.sh ] \
    || fail "concurrent run did not queue the longest script first, queued: $first"
  fm_test_remove_tree "$tmp"
  pass "a concurrent run queues the longest-hint script first"
}

# --max-wall-ms is checked after the run, so it cannot end a run that never
# finishes. A hung script has to become a bounded failure, because an unbounded
# suite is exactly what silently outruns its caller's invocation budget.
test_per_script_timeout_bounds_a_hang() {
  local tmp repo runner hang rc began ended grandchild_pid grandchild waited
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-hang.XXXXXX")
  repo="$tmp/repo"
  runner="$repo/bin/fm-test-run.sh"
  hang=tests/fm-hang-fixture.test.sh
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$runner"
  cp "$ROOT/bin/fm_test_slots.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$ROOT/tests/fm-test-home.sh" "$repo/tests/"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$repo/bin/fm-timeout-lib.sh"
  grandchild_pid="$tmp/grandchild.pid"
  cat >"$repo/$hang" <<'SH'
#!/usr/bin/env bash
echo "ok - fixture is about to hang"
sh -c 'trap "" TERM; echo $$ >"$1"; sleep 600' _ "$GRANDCHILD_PID" &
sleep 600
SH
  chmod +x "$runner" "$repo/$hang"

  began=$(date +%s)
  set +e
  FM_LOAD_SCALE_SAMPLE="1 4" GRANDCHILD_PID="$grandchild_pid" \
    "$runner" --per-script-timeout-secs 3 "$hang" >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  ended=$(date +%s)

  [ "$rc" -ne 0 ] || fail "a terminated script must fail the run: $(cat "$tmp/out")"
  [ "$((ended - began))" -lt 120 ] \
    || fail "the per-script bound did not stop a 600s hang (took $((ended - began))s)"
  grep -Fq 'exceeded the per-script bound' "$tmp/out" \
    || fail "the terminated script was not named: $(cat "$tmp/out")"
  grep -Eq 'FM_TEST_END .* exit=124 ' "$tmp/out" \
    || fail "a terminated script must be recorded as exit 124: $(cat "$tmp/out")"
  # The run still completes and accounts for the script, rather than dying.
  grep -Fq 'FM_TEST_SUMMARY total=1 failed=1' "$tmp/out" \
    || fail "the bounded run did not report a complete summary: $(cat "$tmp/out")"
  [ -s "$grandchild_pid" ] || fail "the hanging fixture did not record its grandchild"
  grandchild=$(cat "$grandchild_pid")
  waited=0
  while kill -0 "$grandchild" 2>/dev/null && [ "$waited" -lt 50 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  if kill -0 "$grandchild" 2>/dev/null; then
    kill -KILL "$grandchild" 2>/dev/null || true
    fail "the timed-out script left grandchild $grandchild running"
  fi

  # 0 keeps the historical unbounded behavior, so no existing caller changes.
  set +e
  "$runner" --per-script-timeout-secs nope "$hang" >"$tmp/o2" 2>"$tmp/e2"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "--per-script-timeout-secs with a non-number must be refused, got $rc"

  fm_test_remove_tree "$tmp"
  pass "--per-script-timeout-secs turns a hung script into a bounded failure"
}

test_pressure_requeues_only_the_interrupted_script() {
  local tmp repo
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-pressure.XXXXXX")
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$ROOT/bin/fm-timeout-lib.sh" "$ROOT/bin/fm_test_slots.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$ROOT/tests/fm-test-home.sh" "$repo/tests/"
  cat >"$repo/tests/fm-brief.test.sh" <<'SH'
echo healthy >> "$EVIDENCE"
sleep 4
SH
  cat >"$repo/tests/fm-composer-lib.test.sh" <<'SH'
if grep -qx interrupted "$EVIDENCE" 2>/dev/null; then
  echo retried >> "$EVIDENCE"
  exit 0
fi
echo interrupted >> "$EVIDENCE"
sleep 600
SH
  EVIDENCE="$tmp/evidence" FM_LOAD_SCALE_SAMPLE="8 4" \
    "$repo/bin/fm-test-run.sh" --per-script-timeout-secs 3 \
    tests/fm-brief.test.sh tests/fm-composer-lib.test.sh >"$tmp/out" 2>&1 ||
    fail "test run with CPU pressure did not finish green: $(cat "$tmp/out")"
  assert_equals "$(printf 'healthy\ninterrupted\nretried')" "$(LC_ALL=C sort "$tmp/evidence")" \
    "only the cutoff script should enter the queue again"
  grep -Eq '^FM_TEST_REQUEUE .+ tests/fm-composer-lib\.test\.sh reason=cpu-pressure$' "$tmp/out" ||
    fail "the pressure cutoff did not requeue the affected script"
  grep -Fq 'FM_TEST_SUMMARY total=2 failed=0' "$tmp/out" ||
    fail "the pressure cutoff affected the final accounting"
  fm_test_remove_tree "$tmp"
  pass "CPU pressure extends active opportunity and only a cutoff script reenters the queue"
}

# The duration regression this guard exists for: a suite whose scripts are all
# green but whose wall clock outgrew its caller's invocation budget. The caller
# gets killed mid-run and retries invisibly, so an over-budget run has to be a
# failure, not a note in the log.
# tests/fm-watch-triage.test.sh finishes in about 434s alone and about 698s
# under CI load, so the automatic --changed bound must leave a slow but healthy
# watcher-wake-lock script room while still bounding a genuinely hung one
# (upstream issue #3869). The stub records the bound the runner hands it.
test_changed_bound_gives_slow_watcher_suites_headroom() {
  local tmp repo script bound rc
  tmp=$(mktemp -d)
  repo="$tmp/repo"
  script=tests/fm-watch-triage.test.sh
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  cp "$ROOT/bin/fm_test_slots.py" "$ROOT/bin/fm_test_selection.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$ROOT/tests/fm-test-home.sh" "$repo/tests/"
  cat >"$repo/bin/fm-timeout-lib.sh" <<'SH'
fm_run_timed() {
  printf '%s\n' "$1" >bound-secs
  shift
  "$@"
}
SH
  cat >"$repo/$script" <<'SH'
#!/usr/bin/env bash
echo "ok - healthy but slow watcher suite"
SH
  chmod +x "$repo/bin/fm-test-run.sh" "$repo/$script"
  git -C "$repo" init -q
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm baseline
  printf '\n' >>"$repo/$script"
  set +e
  (cd "$repo" && bin/fm-test-run.sh --changed --base HEAD) >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "healthy changed watcher script must pass, got $rc: $(cat "$tmp/out" "$tmp/err")"
  [ -s "$repo/bound-secs" ] || fail "changed watcher script did not run under the automatic bound: $(cat "$tmp/out")"
  bound=$(cat "$repo/bound-secs")
  [ "$bound" -ge 1500 ] \
    || fail "automatic --changed bound for $script must be at least 1500s, got ${bound}s"
  fm_test_remove_tree "$tmp"
  pass "the automatic --changed bound gives the slow watcher suite at least 1500s"
}

# A plain list of scripts left tests/fm-procevent.test.sh hung for 8.5 hours
# because only the automatic --changed path had a bound. Every selection gets
# the default unless the caller names one, and an explicit 0 still disables it.
test_every_selection_gets_the_default_bound() {
  local tmp repo script args bound
  tmp=$(mktemp -d)
  repo="$tmp/repo"
  script=tests/fm-plain-list-fixture.test.sh
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  cp "$ROOT/bin/fm_test_slots.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$ROOT/tests/fm-test-home.sh" "$repo/tests/"
  cat >"$repo/bin/fm-timeout-lib.sh" <<'SH'
fm_run_timed() {
  printf '%s\n' "$1" >bound-secs
  shift
  "$@"
}
SH
  printf '#!/usr/bin/env bash\necho "ok - plain fixture"\n' >"$repo/$script"
  chmod +x "$repo/bin/fm-test-run.sh" "$repo/$script"
  for args in "$script" "--jobs 1 $script"; do
    rm -f "$repo/bound-secs"
    # shellcheck disable=SC2086 # $args deliberately splits into runner arguments
    (cd "$repo" && bin/fm-test-run.sh $args) >"$tmp/out" 2>"$tmp/err" \
      || fail "plain run '$args' failed: $(cat "$tmp/out" "$tmp/err")"
    [ -s "$repo/bound-secs" ] || fail "plain run '$args' ran its script without a bound"
    bound=$(cat "$repo/bound-secs")
    [ "$bound" -eq 1500 ] || fail "plain run '$args' got bound ${bound}s, expected the 1500s default"
  done
  rm -f "$repo/bound-secs"
  (cd "$repo" && bin/fm-test-run.sh --per-script-timeout-secs 0 "$script") >"$tmp/out" 2>"$tmp/err" \
    || fail "an explicitly unbounded run failed: $(cat "$tmp/out" "$tmp/err")"
  [ ! -e "$repo/bound-secs" ] || fail "--per-script-timeout-secs 0 still bounded the script"
  fm_test_remove_tree "$tmp"
  pass "every selection runs its scripts under the default bound unless 0 is named"
}

test_max_wall_ms_is_a_result_not_advice() {
  local tmp repo runner fast rc summary_duration budget_duration
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-budget.XXXXXX")
  # This fixture times a one-second sleep. Waiting behind unrelated suites
  # on the host made its passing example exceed the entire minute.
  local -x FM_TEST_LOCK_DIR="$tmp/locks" FM_TEST_HOST_LOCKED=0
  mkdir -p "$FM_TEST_LOCK_DIR"
  repo="$tmp/repo"
  runner="$repo/bin/fm-test-run.sh"
  fast=tests/fm-budget-fixture.test.sh
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$runner"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$ROOT/bin/fm_test_slots.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$ROOT/tests/fm-test-home.sh" "$repo/tests/"
  cat >"$repo/$fast" <<'SH'
#!/usr/bin/env bash
sleep 1
echo "ok - budget fixture"
SH
  chmod +x "$runner" "$repo/$fast"

  # Comfortably inside budget: the run passes and states the budget it met.
  set +e
  "$runner" --max-wall-ms 60000 "$fast" >"$tmp/under" 2>"$tmp/under.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "a run inside its budget must pass, got $rc: $(cat "$tmp/under.err")"
  grep -Eq '^FM_TEST_BUDGET max_wall_ms=60000 duration_ms=[0-9]+$' "$tmp/under" \
    || fail "an inside-budget run did not report the budget: $(cat "$tmp/under")"

  # Same green script, budget it cannot meet: the run must FAIL.
  set +e
  "$runner" --max-wall-ms 500 "$fast" >"$tmp/over" 2>"$tmp/over.err"
  rc=$?
  set -e
  [ "$rc" -eq 1 ] || fail "an over-budget run must fail through the result path, got $rc"
  grep -Eq '^FM_TEST_SUMMARY total=1 failed=0 skipped_gate=0 duration_ms=[0-9]+$' "$tmp/over" \
    || fail "an over-budget run omitted its summary: $(cat "$tmp/over")"
  grep -Eq '^FM_TEST_SUMMARY_FAMILY .+$' "$tmp/over" \
    || fail "an over-budget run omitted its family summary: $(cat "$tmp/over")"
  grep -Eq '^FM_TEST_SLOWEST rank=1 .+$' "$tmp/over" \
    || fail "an over-budget run omitted its slowest result: $(cat "$tmp/over")"
  grep -Eq '^FM_TEST_BUDGET max_wall_ms=500 duration_ms=[0-9]+$' "$tmp/over" \
    || fail "an over-budget run omitted its budget result: $(cat "$tmp/over")"
  summary_duration=$(awk '/^FM_TEST_SUMMARY / { for (i=1;i<=NF;i++) if ($i ~ /^duration_ms=/) { sub(/^duration_ms=/, "", $i); print $i } }' "$tmp/over")
  budget_duration=$(awk '/^FM_TEST_BUDGET / { for (i=1;i<=NF;i++) if ($i ~ /^duration_ms=/) { sub(/^duration_ms=/, "", $i); print $i } }' "$tmp/over")
  [ "$budget_duration" = "$summary_duration" ] \
    || fail "budget verdict used a different duration than the summary: $(cat "$tmp/over")"

  # A malformed budget is refused rather than silently ignored.
  set +e
  "$runner" --max-wall-ms 0 "$fast" >"$tmp/bad" 2>"$tmp/bad.err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "--max-wall-ms 0 must be refused (exit 2), got $rc"
  set +e
  "$runner" --max-wall-ms nope "$fast" >"$tmp/bad2" 2>"$tmp/bad2.err"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "--max-wall-ms with a non-number must be refused (exit 2), got $rc"

  fm_test_remove_tree "$tmp"
  pass "--max-wall-ms fails an over-budget run and refuses a malformed budget"
}

test_jobs_parallel_scheduler_and_failure_propagation() {
  local tmp repo runner evidence fake_bin a b c d rc begin_n end_n
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-jobs-sched.XXXXXX")
  # Inner synthetic failures must not wait for a second real host slot.
  local -x FM_TEST_LOCK_DIR="$tmp" FM_TEST_HOST_LOCKED=0
  repo="$tmp/repo"
  runner="$repo/bin/fm-test-run.sh"
  evidence="$tmp/evidence"
  fake_bin="$tmp/fake-bin"
  a=tests/fm-brief.test.sh
  b=tests/fm-composer-lib.test.sh
  c=tests/fm-lint.test.sh
  d=tests/fm-supervision-instructions.test.sh
  mkdir -p "$repo/bin" "$repo/tests" "$evidence" "$fake_bin"
  cp "$RUNNER" "$runner"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$ROOT/bin/fm_test_slots.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$ROOT/tests/fm-test-home.sh" "$repo/tests/"
  cat >"$fake_bin/stat" <<'SH'
#!/usr/bin/env bash
if [ "$1" = "-c" ] && [ "$2" = "%a" ]; then
  printf '700\n'
  exit 0
fi
if [ "$1" = "-f" ] && [ "$2" = "%Lp" ]; then
  printf '  File: "%s"\n    ID: fake Namelen: 255 Type: ext2/ext3\n700\n' "$3"
  exit 0
fi
exit 1
SH
  # The slow fixture blocks on the replacement fixture's own signal rather than
  # a wall-clock sleep, so a loaded machine cannot let it finish first and turn
  # a correct scheduler into a failure. The bounded deadline is only there so a
  # scheduler that really does wait for the oldest worker still reports instead
  # of hanging.
  cat >"$repo/$a" <<'SH'
#!/usr/bin/env bash
if [ -n "${SCHED_WAIT_FOR_REPLACEMENT:-}" ]; then
  waited=0
  while [ ! -e "$SCHED_EVIDENCE/replacement-started" ] && [ "$waited" -lt 600 ]; do
    sleep 0.05
    waited=$((waited + 1))
  done
fi
touch "$SCHED_EVIDENCE/slow-done"
echo "ok - slow fixture"
SH
  cat >"$repo/$b" <<'SH'
#!/usr/bin/env bash
echo "ok - fast fixture"
SH
  cat >"$repo/$c" <<'SH'
#!/usr/bin/env bash
# Read the evidence before releasing the slow fixture, so the release can never
# race ahead of the check it is being used to make.
if [ -e "$SCHED_EVIDENCE/slow-done" ]; then
  touch "$SCHED_EVIDENCE/replacement-started"
  echo "not ok - scheduler waited for oldest worker"
  exit 1
fi
touch "$SCHED_EVIDENCE/replacement-started"
echo "ok - replacement fixture started before slow fixture finished"
SH
  chmod +x "$runner" "$repo/$a" "$repo/$b" "$repo/$c" "$fake_bin/stat"
  set +e
  # These tiny fixtures must run together to test scheduler refill; host slot
  # admission has its own tests and can otherwise prevent that dependency.
  PATH="$fake_bin:$PATH" SCHED_EVIDENCE="$evidence" SCHED_WAIT_FOR_REPLACEMENT=1 \
    FM_TEST_SKIP_HOST_LOCK=1 "$runner" --jobs 2 --json "$tmp/timing.json" \
    "$a" "$b" "$c" >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || { cat "$tmp/out" "$tmp/err"; fm_test_remove_tree "$tmp"; fail "jobs=2 must refill the first completed slot"; }
  begin_n=$(grep -c '^FM_TEST_BEGIN ' "$tmp/out" || true)
  end_n=$(grep -c '^FM_TEST_END ' "$tmp/out" || true)
  [ "$begin_n" -eq 3 ] || fail "expected 3 BEGIN markers, got $begin_n"
  [ "$end_n" -eq 3 ] || fail "expected 3 END markers, got $end_n"
  grep -q 'FM_TEST_SUMMARY total=3 failed=0' "$tmp/out" \
    || fail "summary missing for jobs run: $(grep FM_TEST_SUMMARY "$tmp/out")"
  python3 -c '
import json,sys
doc=json.load(open(sys.argv[1]))
assert doc["summary"]["total"]==3
assert doc["summary"]["failed"]==0
assert "jobs=2" in doc["selection"]
' "$tmp/timing.json" || { fm_test_remove_tree "$tmp"; fail "jobs JSON artifact wrong"; }

  # Non-proven path is refused before any worker starts (no race masking).
  cat >"$tmp/fail.test.sh" <<'SH'
#!/usr/bin/env bash
echo "not ok - deliberate fail"
exit 1
SH
  chmod +x "$tmp/fail.test.sh"
  set +e
  "$runner" --jobs 2 "$a" "$tmp/fail.test.sh" >"$tmp/out3" 2>"$tmp/err3"
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "jobs with non-proven fail fixture must refuse before run, got $rc"

  # Parallel failure propagation stays inside the private runner fixture.
  cat >"$repo/$b" <<'SH'
#!/usr/bin/env bash
echo "not ok - deliberate proven-set fail"
exit 1
SH
  chmod +x "$repo/$b"
  set +e
  SCHED_EVIDENCE="$evidence" "$runner" --jobs 2 "$a" "$b" >"$tmp/out4" 2>"$tmp/err4"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || { fm_test_remove_tree "$tmp"; fail "jobs aggregate must be non-zero when a proven worker fails"; }
  grep -q 'FM_TEST_SUMMARY total=2 failed=1' "$tmp/out4" \
    || { fm_test_remove_tree "$tmp"; fail "jobs failure summary wrong: $(grep FM_TEST_SUMMARY "$tmp/out4")"; }

  cat >"$repo/$d" <<'SH'
#!/usr/bin/env bash
echo "skip: herdr not found" >&2
exit 0
SH
  chmod +x "$repo/$d"
  set +e
  "$runner" --jobs 2 --fail-on-gate-skip 'herdr not found' "$d" >"$tmp/out5" 2>"$tmp/err5"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || { fm_test_remove_tree "$tmp"; fail "parallel stderr gate skip must hard-fail"; }
  grep -q 'FM_TEST_SUMMARY total=1 failed=1' "$tmp/out5" \
    || { fm_test_remove_tree "$tmp"; fail "parallel stderr hard-fail summary wrong: $(grep FM_TEST_SUMMARY "$tmp/out5")"; }

  "$runner" --jobs 2 "$d" >"$tmp/out6" 2>"$tmp/err6" \
    || { fm_test_remove_tree "$tmp"; fail "ordinary parallel stderr gate skip must remain successful"; }
  grep -Eq '^FM_TEST_END .+ exit=0 duration_ms=[0-9]+ gate_skip=true$' "$tmp/out6" \
    || { fm_test_remove_tree "$tmp"; fail "parallel stderr gate skip was not recorded"; }
  grep -q 'FM_TEST_SUMMARY total=1 failed=0 skipped_gate=1' "$tmp/out6" \
    || { fm_test_remove_tree "$tmp"; fail "parallel stderr skip summary wrong: $(grep FM_TEST_SUMMARY "$tmp/out6")"; }

  fm_test_remove_tree "$tmp"
  pass "jobs scheduler runs proven scripts; failure propagates; non-proven refused"
}

# While a suite runs, the runner waits for it without forking a sleep every
# 0.01 s for the whole run: its poll backs off to a quarter second.
# A failing suite whose output carries its recorded pre-existing failure
# (tests/known-red.tsv) is marked with its owner and still counts as failed;
# another failure in the same suite is not marked.
test_known_red_failure_is_marked() {
  local tmp repo runner out rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-known-red.XXXXXX")
  repo="$tmp/repo"
  runner="$repo/bin/fm-test-run.sh"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$runner"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$ROOT/bin/fm_test_slots.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$ROOT/tests/fm-test-home.sh" "$repo/tests/"
  # shellcheck disable=SC2016 # The fixture expands it when it runs.
  printf '#!/usr/bin/env bash\necho "not ok - ${FIXTURE_FAILURE:-recorded breakage}"\nexit 1\n' > "$repo/tests/fm-brief.test.sh"
  printf '# comment\ntests/fm-brief.test.sh\trecorded breakage\troot-task-1\n' > "$repo/tests/known-red.tsv"
  chmod +x "$runner" "$repo/tests/fm-brief.test.sh"
  set +e
  out=$(cd "$repo" && FM_TEST_SKIP_HOST_LOCK=1 FM_TEST_REMOTE=0 "$runner" tests/fm-brief.test.sh 2>/dev/null)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || { fm_test_remove_tree "$tmp"; fail "a known failure stopped counting as a failure"; }
  case "$out" in
    *"FM_TEST_KNOWN_RED tests/fm-brief.test.sh owner=root-task-1 failure=recorded breakage"*) ;;
    *) fm_test_remove_tree "$tmp"; fail "a recorded pre-existing failure was not marked: $out" ;;
  esac
  set +e
  out=$(cd "$repo" && FIXTURE_FAILURE='new breakage' FM_TEST_SKIP_HOST_LOCK=1 FM_TEST_REMOTE=0 "$runner" tests/fm-brief.test.sh 2>/dev/null)
  set -e
  fm_test_remove_tree "$tmp"
  case "$out" in *FM_TEST_KNOWN_RED*) fail "a different failure was marked as known: $out" ;; esac
  pass "a recorded pre-existing failure is marked with its owner and still fails"
}

test_job_wait_backs_off_its_poll() {
  local tmp repo runner fake_bin real_sleep a b rc count pauses
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-job-wait.XXXXXX")
  repo="$tmp/repo"
  runner="$repo/bin/fm-test-run.sh"
  fake_bin="$tmp/fake-bin"
  real_sleep=$(command -v sleep)
  a=tests/fm-brief.test.sh
  b=tests/fm-composer-lib.test.sh
  mkdir -p "$repo/bin" "$repo/tests" "$fake_bin"
  cp "$RUNNER" "$runner"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$ROOT/bin/fm_test_slots.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$ROOT/tests/fm-test-home.sh" "$repo/tests/"
  # Log only the pauses of the runner itself, not those of the suites it runs.
  cat >"$fake_bin/sleep" <<SH
#!/usr/bin/env bash
case "\$(ps -o args= -p "\$PPID" 2>/dev/null)" in
  *fm-test-run.sh*) printf '%s\n' "\$1" >> "$tmp/pauses" ;;
esac
exec "$real_sleep" "\$@"
SH
  cat >"$repo/$a" <<SH
#!/usr/bin/env bash
"$real_sleep" 3
echo "ok - slow fixture"
SH
  cat >"$repo/$b" <<'SH'
#!/usr/bin/env bash
echo "ok - fast fixture"
SH
  chmod +x "$runner" "$repo/$a" "$repo/$b" "$fake_bin/sleep"
  set +e
  PATH="$fake_bin:$PATH" FM_TEST_SKIP_HOST_LOCK=1 FM_TEST_REMOTE=0 "$runner" --jobs 2 "$a" "$b" >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || { cat "$tmp/out" "$tmp/err"; fm_test_remove_tree "$tmp"; fail "the two-suite run failed"; }
  count=$(wc -l 2>/dev/null < "$tmp/pauses" || echo 0)
  count=${count//[[:space:]]/}
  pauses=$(sort -u "$tmp/pauses" 2>/dev/null | tr '\n' ' ')
  fm_test_remove_tree "$tmp"
  # Bash 4+ pauses without starting a process; Bash 3.2 backs off its sleeps.
  if [ "${BASH_VERSINFO[0]}" -ge 4 ]; then
    [ "$count" -eq 0 ] || fail "the runner started $count sleep processes while it waited: $pauses"
    pass "the runner waits for a suite without starting a process per pause"
    return
  fi
  [ "$count" -le 60 ] || fail "the runner polled $count times while one suite ran three seconds: $pauses"
  case " $pauses" in *" 0.25 "*) ;; *) fail "the runner's poll did not back off to a quarter second: $pauses" ;; esac
  pass "the runner backs off its poll while a suite runs ($count pauses in three seconds)"
}

# A run waiting for a host slot backs off its poll to one second and avoids
# rescanning the shared lock directory while every slot it can take is held.
test_slot_waiter_avoids_scanning_when_full() {
  local tmp
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-slot-backoff.XXXXXX")
  python3 -B - "$ROOT/bin" "$tmp" <<'PYTEST' || { fm_test_remove_tree "$tmp"; fail "a run waiting for a host slot scanned while all slots were held or failed to back off"; }
import fcntl, os, subprocess, sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import fm_test_slots as slots
root = Path(sys.argv[2])
locks = root / "locks"
locks.mkdir()
for name in ("FM_TEST_LAUNCHER", "FM_TEST_SLOT_TOKEN", "FM_TEST_PUBLISH"):
    os.environ.pop(name, None)
os.environ.update(FM_TEST_LOCK_DIR=str(locks), FM_TEST_OWNER="waiting-task")
other = open(locks / f"firstmate-test-{os.getuid()}-1.lock", "w")
fcntl.flock(other, fcntl.LOCK_EX)
other.write("1 other\n")
other.flush()
owner = subprocess.Popen(["sleep", "300"])
ready = root / "ready"
pauses = []
idle_scans = []


def audit(event, args):
    if event == "os.scandir" and os.fspath(args[0]) == str(locks) and 0 < len(pauses) < 12:
        idle_scans.append(len(pauses))


def fake_sleep(seconds):
    if ready.exists():
        owner.kill()
        owner.wait()
        return
    pauses.append(seconds)
    if len(pauses) == 12:
        other.close()


slots.time.sleep = fake_sleep
sys.addaudithook(audit)
try:
    rc = slots.hold(1, str(ready), str(root / "notice"), os.getpid(), owner.pid, False)
finally:
    if owner.poll() is None:
        owner.kill()
        owner.wait()
assert rc == 0 and ready.exists(), f"the waiter did not take the freed slot (exit {rc})"
assert len(pauses) == 12, f"the waiter took the slot after {len(pauses)} polls, not when it was freed"
assert pauses[0] <= 0.1, f"the first poll waited {pauses[0]} s"
assert all(a <= b for a, b in zip(pauses, pauses[1:])), f"the poll pauses shrank: {pauses}"
assert max(pauses) == 1.0, f"the poll pauses never reached one second: {pauses}"
assert not idle_scans, f"the saturated waiter rescanned the lock directory after polls {idle_scans}"
PYTEST
  fm_test_remove_tree "$tmp"
  pass "a run waiting for a host slot backs off without rescanning while every slot is held"
}

# Checking that the launcher still owns the runner must not start a process
# per poll. A waiter still gives up its turn soon after its launcher exits.
test_slot_waiter_starts_no_process_per_poll() {
  local tmp
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-slot-wait.XXXXXX")
  python3 - "$ROOT/bin/fm_test_slots.py" "$tmp" <<'PYTEST' || { fm_test_remove_tree "$tmp"; fail "a waiting run starts a process per poll or outlives its launcher"; }
import fcntl, os, shutil, signal, subprocess, sys, time
from pathlib import Path
slots_py, root = sys.argv[1], Path(sys.argv[2])
# Without /proc (macOS) the waiter asks ps, at most once a second.
NO_PROC = ("import os, runpy, sys; real = os.path.exists; "
           "os.path.exists = lambda path: False if str(path).startswith('/proc/') else real(path); "
           "sys.argv = sys.argv[1:]; runpy.run_path(sys.argv[0], run_name='__main__')")


def wait_case(name, proc):
    tmp = root / name
    locks, fake = tmp / "locks", tmp / "fake-bin"
    locks.mkdir(parents=True)
    fake.mkdir()
    calls = tmp / "ps-calls"
    (fake / "ps").write_text('#!/bin/sh\necho x >> "%s"\nexec "%s" "$@"\n' % (calls, shutil.which("ps")))
    (fake / "ps").chmod(0o755)
    held = []
    for number in (1, 2):
        stream = open(locks / f"firstmate-test-{os.getuid()}-{number}.lock", "w")
        fcntl.flock(stream, fcntl.LOCK_EX)
        stream.write("1 other\n")
        stream.flush()
        held.append(stream)
    launcher = subprocess.Popen(["bash", "-c", 'sleep 300 & echo $! > "$1"; wait', "launcher", str(tmp / "runner.pid")],
                                start_new_session=True)
    for _ in range(100):
        if (tmp / "runner.pid").exists() and (tmp / "runner.pid").read_text().strip():
            break
        time.sleep(0.05)
    runner = int((tmp / "runner.pid").read_text())
    env = dict(os.environ, PATH=f"{fake}:{os.environ['PATH']}", FM_TEST_LOCK_DIR=str(locks),
               FM_TEST_OWNER="waiting-task", FM_TEST_LAUNCHER=str(launcher.pid))
    env.pop("FM_TEST_SLOT_TOKEN", None)
    ready = tmp / "ready"
    args = [slots_py, "2", str(ready), str(tmp / "notice"), str(runner), str(runner), "0"]
    command = [sys.executable, "-B"] + (args if proc else ["-c", NO_PROC] + args)
    waiter = subprocess.Popen(command, env=env, stderr=subprocess.DEVNULL)
    try:
        time.sleep(2.5)
        assert waiter.poll() is None, f"{name}: the waiter stopped while its launcher was alive"
        count = len(calls.read_text().splitlines()) if calls.exists() else 0
        limit = 0 if proc and Path("/proc/self/stat").exists() else 4
        assert count <= limit, f"{name}: a waiter started {count} ps processes in 2.5 seconds"
        launcher.kill()
        launcher.wait()
        assert waiter.wait(timeout=10) == 130, f"{name}: the waiter kept its turn after its launcher exited"
        assert Path(str(ready) + ".abandoned").exists(), f"{name}: the waiter did not record its abandoned turn"
    finally:
        if waiter.poll() is None:
            waiter.kill()
            waiter.wait()
        if launcher.poll() is None:
            launcher.kill()
            launcher.wait()
        try:
            os.kill(runner, signal.SIGKILL)
        except ProcessLookupError:
            pass
        for stream in held:
            stream.close()


wait_case("proc", True)
wait_case("ps", False)
PYTEST
  fm_test_remove_tree "$tmp"
  pass "a run waiting for a host slot starts no process per poll and leaves when its launcher exits"
}

# A configured remote test host runs each suite first. Its pass or failure
# with a verdict is the result; an exit without a verdict repeats locally, the copy is removed with the run,
# FM_TEST_REMOTE=0 or an unreachable host keeps the run local, and a suite
# whose local wrapper ends is stopped on the host too. The fake ssh runs the
# "remote" command here under its own HOME.
# The host's copy has the checkout's history, default and current branches and
# remotes, without any credential in a remote address. Uncommitted work is one
# commit on top, and a later run sends only the commits the host's store lacks.
test_remote_copy_keeps_history() {
  local tmp repo fakebin remote_home config out base second third
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-history.XXXXXX")
  repo="$tmp/repo" remote_home="$tmp/remote-home" config="$tmp/test-remote" fakebin="$tmp/fakebin"
  mkdir -p "$repo/bin" "$repo/tests" "$remote_home" "$fakebin" "$tmp/remote-locks"
  printf 'import os\nos.getloadavg = lambda: (0, 0, 0)\n' >"$fakebin/sitecustomize.py"
  cp "$RUNNER" "$ROOT/bin/fm_test_slots.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$ROOT/tests/fm-test-home.sh" "$repo/tests/"
  cat >"$repo/tests/fm-history.test.sh" <<'SH'
#!/usr/bin/env bash
printf 'branch=%s main=%s commits=%s parent=%s origin=%s clean=%s dirty=%s\n' \
  "$(git symbolic-ref --short HEAD)" "$(git rev-parse main)" "$(git rev-list --count HEAD)" "$(git rev-parse HEAD~1)" \
  "$(git remote get-url origin)" "$(git status --porcelain | wc -l | tr -d ' ')" "$(cat tests/dirty.txt)"
SH
  git -C "$repo" init -q -b work || fail 'history fixture repository'
  git -C "$repo" add -A
  git -C "$repo" -c user.name=T -c user.email=t@example.invalid commit -qm first
  git -C "$repo" branch main
  base=$(git -C "$repo" rev-parse main)
  git -C "$repo" -c user.name=T -c user.email=t@example.invalid commit -q --allow-empty -m second
  second=$(git -C "$repo" rev-parse HEAD)
  git -C "$repo" remote add origin 'https://user:secret-token@example.invalid/repo.git'
  printf 'dirty\n' >"$repo/tests/dirty.txt"
  cat >"$fakebin/ssh" <<SH
#!/usr/bin/env bash
while [ "\$#" -gt 2 ]; do shift; done
printf '%s\n' "\$2" >> "$tmp/ssh.log"
HOME="$remote_home" FM_TEST_LOCK_DIR="$tmp/remote-locks" PYTHONPATH="$fakebin" exec bash -c "\$2"
SH
  chmod +x "$fakebin/ssh"
  printf 'tester@fixture-host\n' >"$config"
  PATH="$fakebin:$PATH" bash "$ROOT/bin/fm-test-remote.sh" prepare "$config" "$repo" first \
    || fail 'prepare a copy with history'
  out=$(PATH="$fakebin:$PATH" bash "$ROOT/bin/fm-test-remote.sh" run "$config" first tests/fm-history.test.sh) \
    || fail "the history suite failed on the host: $out"
  [ "$out" = "branch=work main=$base commits=3 parent=$second origin=https://example.invalid/repo.git clean=0 dirty=dirty" ] \
    || fail "the host's copy lost the checkout's history, branch, remote or work: $out"
  ! grep -rq secret-token "$remote_home" "$tmp/ssh.log" || fail 'a remote credential reached the host'
  PATH="$fakebin:$PATH" bash "$ROOT/bin/fm-test-remote.sh" cleanup "$config" first || fail 'clean the first copy'
  [ "$(find "$remote_home/fm-test-remote" -mindepth 1 -maxdepth 1 ! -name .slots -exec basename {} \;)" = .history.git ] || fail 'the copy outlived its run or the store did not'

  git -C "$repo" -c user.name=T -c user.email=t@example.invalid commit -q --allow-empty -m third
  third=$(git -C "$repo" rev-parse HEAD)
  rm "$repo/tests/dirty.txt"
  printf 'later\n' >"$repo/tests/dirty.txt"
  git -C "$repo" add tests/dirty.txt
  git -C "$repo" -c user.name=T -c user.email=t@example.invalid commit -qm fourth
  : >"$tmp/ssh.log"
  # A copy a lost run left behind goes once it is over a day old; a younger
  # one may still belong to a live run and stays.
  mkdir "$remote_home/fm-test-remote/lost-old" "$remote_home/fm-test-remote/lost-recent"
  python3 -c 'import os, sys, time
for path, hours in ((sys.argv[1], 25), (sys.argv[2], 1)):
    then = time.time() - hours * 3600
    os.utime(path, (then, then))' "$remote_home/fm-test-remote/lost-old" "$remote_home/fm-test-remote/lost-recent"
  PATH="$fakebin:$PATH" bash "$ROOT/bin/fm-test-remote.sh" prepare "$config" "$repo" second \
    || fail 'prepare a later copy'
  [ ! -e "$remote_home/fm-test-remote/lost-old" ] || fail 'a copy lost for over a day outlived the next prepare'
  [ -d "$remote_home/fm-test-remote/lost-recent" ] || fail 'prepare removed a copy younger than a day'
  out=$(PATH="$fakebin:$PATH" bash "$ROOT/bin/fm-test-remote.sh" run "$config" second tests/fm-history.test.sh) \
    || fail "the later history suite failed on the host: $out"
  [ "$out" = "branch=work main=$base commits=4 parent=$third origin=https://example.invalid/repo.git clean=0 dirty=later" ] \
    || fail "a clean checkout was not copied at its own commit: $out"
  [ "$(git -C "$remote_home/fm-test-remote/.history.git" for-each-ref refs/fm/ | wc -l | tr -d ' ')" = 3 ] \
    || fail 'the store did not keep one tip per sent commit'
  git -C "$remote_home/fm-test-remote/.history.git" for-each-ref --format='%(refname)' refs/fm/ |
    grep -q "refs/fm/$second" || fail 'the first tip was not reused as the later prerequisite'
  rm -rf "$tmp"
  pass "the host's copy has the checkout's history, branches and remotes, sent incrementally"
}

test_remote_and_local_share_host_slot() {
  local tmp
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-shared-slot.XXXXXX")
  python3 - "$ROOT" "$tmp" <<'PYTEST' || { fm_test_remove_tree "$tmp"; fail 'local and remote suites did not share a host slot'; }
import fcntl, os, pathlib, shutil, signal, subprocess, sys, time
root, tmp = map(pathlib.Path, sys.argv[1:])
repo, host, locks, fake = (tmp / name for name in ('repo', 'host', 'locks', 'fake'))
for path in (repo / 'bin', repo / 'tests', host, locks, fake):
    path.mkdir(parents=True)
for name in ('fm-test-run.sh', 'fm-test-remote.sh', 'fm_test_slots.py', 'fm-timeout-lib.sh'):
    shutil.copy(root / 'bin' / name, repo / 'bin' / name)
for name in ('git-config-helpers.sh', 'fm-test-home.sh'):
    shutil.copy(root / 'tests' / name, repo / 'tests' / name)
(fake / 'getconf').write_text('#!/bin/sh\necho 2\n')
(fake / 'getconf').chmod(0o755)
(fake / 'sitecustomize.py').write_text('import os\nos.getloadavg = lambda: (0, 0, 0)\nos.cpu_count = lambda: 4\n')
(fake / 'ssh').write_text('#!/bin/bash\nwhile [ "$#" -gt 2 ]; do shift; done\n'
                          + 'export HOME="%s" FM_TEST_LOCK_DIR="%s" PYTHONPATH="%s"\n' % (host, locks, fake)
                          + 'exec bash -c "$2"\n')
(fake / 'ssh').chmod(0o755)
(repo / 'tests/local.test.sh').write_text('#!/bin/bash\ntouch "%s"\nwhile [ ! -e "%s" ]; do sleep 0.1; done\necho "ok - local"\n' % (tmp / 'local-start', tmp / 'release'))
(repo / 'tests/remote.test.sh').write_text('#!/bin/bash\ntouch "%s"\necho "ok - remote"\n' % (tmp / 'remote-start'))
config = tmp / 'remote-config'
config.write_text('fixture-host\n')
env = dict(os.environ, PATH=str(fake) + os.pathsep + os.environ['PATH'], FM_TEST_LOCK_DIR=str(locks),
           FM_TEST_REMOTE='0', FM_TEST_HOST_LOCKED='0', FM_USAGE_PROFILE='off', FM_LIVE='0')
for key in ('FM_TEST_SLOT_TOKEN', 'FM_TEST_OWNER', 'FM_TEST_LAUNCHER', 'FM_TASK_ID'):
    env.pop(key, None)
remote = root / 'bin/fm-test-remote.sh'
subprocess.run(['git', 'init', '-q', str(repo)], env=env, check=True, timeout=30)
subprocess.run(['bash', str(remote), 'prepare', str(config), str(repo), 'fixture'], env=env, check=True,
               timeout=90)
children = []
def until(predicate, label):
    for _ in range(600):
        if predicate():
            return
        time.sleep(0.1)
    raise AssertionError('timed out waiting for ' + label)
try:
    local = subprocess.Popen(['bash', str(repo / 'bin/fm-test-run.sh'), 'tests/local.test.sh'],
                             cwd=repo, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                             start_new_session=True)
    children.append(local)
    until(lambda: (tmp / 'local-start').exists() or local.poll() is not None, 'local start')
    assert local.poll() is None and (tmp / 'local-start').exists(), 'local suite did not start'
    remote_env = dict(env, FM_TEST_REMOTE_PHASE_FILE=str(tmp / 'phase'))
    other = subprocess.Popen(['bash', str(remote), 'run', str(config), 'fixture', 'tests/remote.test.sh'],
                             env=remote_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                             start_new_session=True)
    children.append(other)
    until(lambda: (tmp / 'phase').exists() and (tmp / 'phase').read_text().strip() == 'queued'
          or other.poll() is not None, 'remote queue')
    assert not (tmp / 'remote-start').exists(), 'remote suite bypassed the occupied local slot'
    assert other.poll() is None, 'remote suite exited instead of queueing'
    (tmp / 'release').touch()
    assert local.wait(timeout=60) == 0, 'local suite failed'
    assert other.wait(timeout=60) == 0, 'remote suite failed after release'
    assert (tmp / 'remote-start').exists(), 'remote suite did not start after release'
    # An older local holder wrote only its PID in the same numbered slot.
    (tmp / 'remote-start').unlink()
    with (locks / ('firstmate-test-%d-1.lock' % os.getuid())).open('w+') as legacy:
        legacy.write('%d\n' % os.getpid())
        legacy.flush()
        fcntl.flock(legacy, fcntl.LOCK_EX)
        legacy_env = dict(env, FM_TEST_REMOTE_PHASE_FILE=str(tmp / 'legacy-phase'))
        old = subprocess.Popen(['bash', str(remote), 'run', str(config), 'fixture', 'tests/remote.test.sh'],
                               env=legacy_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                               start_new_session=True)
        children.append(old)
        until(lambda: (tmp / 'legacy-phase').exists() and (tmp / 'legacy-phase').read_text().strip() == 'queued'
              or old.poll() is not None, 'legacy slot queue')
        assert old.poll() is None and not (tmp / 'remote-start').exists(), 'remote bypassed legacy holder'
        fcntl.flock(legacy, fcntl.LOCK_UN)
    assert old.wait(timeout=60) == 0 and (tmp / 'remote-start').exists(), 'remote did not resume after legacy holder'
    # Old senders lock a zero-based file in the receiver's account. Their
    # suite must finish normally before this one-slot host can grant a turn.
    (tmp / 'remote-start').unlink()
    pool = host / 'fm-test-remote' / '.slots'
    pool.mkdir(exist_ok=True)
    with (pool / '0').open('w+') as prior, (tmp / 'upgrade-log').open('w') as log:
        fcntl.flock(prior, fcntl.LOCK_EX)
        upgraded = subprocess.Popen(['bash', str(remote), 'run', str(config), 'fixture', 'tests/remote.test.sh'],
                                    env=dict(env, FM_TEST_REMOTE_PHASE_FILE=str(tmp / 'upgrade-phase')),
                                    stdout=subprocess.DEVNULL, stderr=log, start_new_session=True)
        children.append(upgraded)
        until(lambda: (tmp / 'upgrade-phase').exists() or upgraded.poll() is not None, 'upgrade queue')
        # Wait for the holder itself to observe contention, not just the
        # wrapper's initial queued heartbeat before admission.
        until(lambda: 'waiting for host test slots' in (tmp / 'upgrade-log').read_text()
              or upgraded.poll() is not None, 'upgrade holder')
        assert upgraded.poll() is None and not (tmp / 'remote-start').exists(), 'remote bypassed old sender'
        fcntl.flock(prior, fcntl.LOCK_UN)
    assert upgraded.wait(timeout=60) == 0 and (tmp / 'remote-start').exists(), 'lost remote after upgrade'

    # Two local turns on four CPUs must share the surplus reservations.
    # An older client can still take a free numbered seat, including after
    # a partial acquisition failed or a holder exited unexpectedly.
    def start_holder(key, *, nested=False, priority=False):
        ready, notice = tmp / key, tmp / (key + '-notice')
        pid = str(os.getpid())
        # An old remote suite starts its inner runner in a private HOME.
        receiver = [str(tmp / 'old-private-home')] if nested else []
        p = subprocess.Popen([sys.executable, '-B', str(repo / 'bin/fm_test_slots.py'), '2',
                              str(ready), str(notice), pid, pid, '0', *receiver], start_new_session=True,
                             env=dict(env, FM_TEST_LOCK_DIR=str(host), FM_TEST_OWNER=key, PYTHONPATH=str(fake),
                                      FM_TEST_PUBLISH='1' if priority else '0'),
                             stderr=subprocess.DEVNULL)
        children.append(p)
        until(lambda: ready.exists() or notice.exists() or p.poll() is not None, key)
        assert p.poll() is None, key + ' holder failed'
        return p

    def free_numbers():
        available = []
        for i in range(4):
            with (pool / str(i)).open('a+') as record:
                try:
                    fcntl.flock(record, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    available.append(i)
                except BlockingIOError:
                    pass
        return available

    with (pool / '3').open('a+') as overflow:
        fcntl.flock(overflow, fcntl.LOCK_EX)
        first = start_holder('first')
        assert not (tmp / 'first').exists(), 'local suite bypassed a legacy overflow holder'
        assert free_numbers() == [0, 1, 2], 'a waiting holder retained legacy capacity'
    until(lambda: (tmp / 'first').exists(), 'local turn after overflow release')
    assert free_numbers() == [1], 'legacy pool did not preserve the unused seat'
    second = start_holder('second')
    assert (tmp / 'second').exists() and free_numbers() == [], 'two grants did not fill the old pool'
    first.kill()
    first.wait(timeout=10)
    assert free_numbers() == [0], 'interruption lost capacity or exposed a surplus seat'
    second.terminate()
    second.wait(timeout=10)
    assert free_numbers() == list(range(4)), 'last holder left old slots reserved'
    # Two older runners can consume the same number in independent pools.
    with (host / ('firstmate-test-%d-1.lock' % os.getuid())).open('w+') as local_old, (pool / '0').open('a+') as remote_old:
        local_old.write('%d\n' % os.getpid())
        local_old.flush()
        fcntl.flock(local_old, fcntl.LOCK_EX)
        for mode in ('normal', 'priority'):
            fcntl.flock(remote_old, fcntl.LOCK_EX)
            pending = start_holder(mode, priority=mode == 'priority')
            assert not (tmp / mode).exists(), 'charged two old holders as one'
            counts = subprocess.check_output([sys.executable, '-B', str(repo / 'bin/fm_test_slots.py')],
                                             env=dict(env, FM_TEST_LOCK_DIR=str(host)), text=True)
            assert counts.split() == ['2', '1', '1'], 'yielded waiter disappeared from demand'
            inner = start_holder('inner-' + mode, nested=True)
            assert (tmp / ('inner-' + mode)).exists(), 'blocked waiter kept the old suite from releasing its own slot'
            assert not (tmp / mode).exists(), 'blocked waiter took the inner turn'
            inner.terminate()
            inner.wait(timeout=10)
            fcntl.flock(remote_old, fcntl.LOCK_UN)
            until(lambda: (tmp / mode).exists(), 'turn after one old holder left')
            pending.terminate()
            pending.wait(timeout=10)
finally:
    for child in children:
        if child.poll() is None:
            os.killpg(child.pid, signal.SIGTERM)
            child.wait(timeout=30)
    subprocess.run(['bash', str(remote), 'cleanup', str(config), 'fixture'], env=env,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)
PYTEST
  fm_test_remove_tree "$tmp"
  pass 'local and remote suites share the host slot and resume after its release'
}

if [ "${FM_TEST_ONLY:-}" = test_remote_and_local_share_host_slot ]; then
  test_remote_and_local_share_host_slot
  exit 0
fi

test_remote_test_host() {
  local tmp repo fakebin remote_home config waited out remote_stop suite_root
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-remote.XXXXXX")
  local -x FM_TEST_LOCK_DIR="$tmp" FM_TEST_HOST_LOCKED=0
  repo="$tmp/repo" remote_home="$tmp/remote-home" config="$tmp/config" fakebin="$tmp/fakebin"
  mkdir -p "$repo/bin" "$repo/tests" "$remote_home" "$config" "$fakebin" "$tmp/remote-locks"
  cat >"$fakebin/sitecustomize.py" <<PYTHON
import os
os.getloadavg = lambda: (100000, 100000, 100000) if os.path.exists("$tmp/overload") else (0, 0, 0)
PYTHON
  cp "$RUNNER" "$repo/bin/fm-test-run.sh"
  cp "$ROOT/bin/fm-test-remote.sh" "$ROOT/bin/fm_test_slots.py" "$ROOT/bin/fm-timeout-lib.sh" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$ROOT/tests/fm-test-home.sh" "$repo/tests/"
  chmod +x "$repo/bin/fm-test-run.sh"
  cat >"$repo/tests/fm-remote-pass.test.sh" <<'SH'
#!/usr/bin/env bash
echo "ok - pass ran in $PWD"
SH
  cat >"$repo/tests/fm-remote-differs.test.sh" <<'SH'
#!/usr/bin/env bash
case "$PWD" in */fm-test-remote/*) echo "not ok - this host differs" ;; *) echo "ok - differs ran in $PWD" ;; esac
SH
  cat >"$repo/tests/fm-remote-fails.test.sh" <<'SH'
#!/usr/bin/env bash
echo "not ok - fails in $PWD"
SH
  cat >"$repo/tests/fm-remote-noverdict.test.sh" <<'SH'
#!/usr/bin/env bash
case "$PWD" in */fm-test-remote/*) exit 3 ;; *) echo "ok - no verdict there, ran in $PWD" ;; esac
SH
  cat >"$repo/tests/fm-remote-escape.test.sh" <<'SH'
#!/usr/bin/env bash
case "$PWD" in
  */fm-test-remote/*) FM_HOME="$PWD" bash -c ':' || : ;;
  *) echo "ok - the isolation failure was repeated locally" ;;
esac
SH
  cat >"$repo/tests/fm-remote-long.test.sh" <<'SH'
#!/usr/bin/env bash
trap 'echo stopped > "$PWD/stopped"; exit 143' TERM
printf '%s\n' "$FM_TEST_HOME_SCOPE" > "$PWD/suite-root"
: > "$PWD/started"
sleep 30 &
wait
SH
  git -C "$repo" init -q || fail 'remote fixture repository'
  cat >"$fakebin/ssh" <<SH
#!/usr/bin/env bash
while [ "\$#" -gt 2 ]; do shift; done
printf '%s\n' "\$1" >> "$tmp/ssh.log"
[ ! -e "$tmp/unreachable" ] || exit 255
HOME="$remote_home" FM_TEST_LOCK_DIR="$tmp/remote-locks" PYTHONPATH="$fakebin" exec bash -c "\$2"
SH
  chmod +x "$fakebin/ssh"
  printf 'tester@fixture-host\n-o\nIdentitiesOnly=yes\n' >"$config/test-remote"

  ! (cd "$repo" && PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$config" FM_TEST_REMOTE=1 bin/fm-test-run.sh \
      tests/fm-remote-pass.test.sh tests/fm-remote-differs.test.sh tests/fm-remote-fails.test.sh \
      tests/fm-remote-noverdict.test.sh tests/fm-remote-escape.test.sh) \
    >"$tmp/out" 2>"$tmp/err" || fail 'a suite failing everywhere passed a remote run'
  grep -q '^ok - pass ran in .*/fm-test-remote/' "$tmp/out" \
    || fail "a passing suite did not run on the remote host: $(cat "$tmp/out" "$tmp/err")"
  grep -q '^not ok - this host differs' "$tmp/out" \
    || fail "a remote failure with a verdict was not the suite's result: $(cat "$tmp/out")"
  ! grep -q '^ok - differs ran in' "$tmp/out" || fail 'a remote failure with a verdict was repeated locally'
  grep -q '^not ok - fails in .*/fm-test-remote/' "$tmp/out" || fail "the remote failure was not kept: $(cat "$tmp/out")"
  grep '^ok - no verdict there, ran in' "$tmp/out" | grep -vq 'fm-test-remote/' \
    || fail "a remote run without a verdict was not repeated locally: $(cat "$tmp/out")"
  grep -q 'FM_TEST_REMOTE_REPEAT .* tests/fm-remote-noverdict.test.sh' "$tmp/err" \
    || fail "the local repeat was not reported: $(cat "$tmp/err")"
  ! grep -q 'FM_TEST_REMOTE_REPEAT .* tests/fm-remote-differs.test.sh' "$tmp/err" \
    || fail 'a remote verdict was reported as repeated'
  grep -q '^not ok - test home isolation: FM_HOME resolved to .*fm-test-remote/' "$tmp/out" \
    || fail "the remote isolation failure was not kept: $(cat "$tmp/out")"
  ! grep -q 'FM_TEST_REMOTE_REPEAT .* tests/fm-remote-escape.test.sh' "$tmp/err" \
    || fail 'a remote isolation failure was repeated locally'
  grep -q '^FM_TEST_SUMMARY total=5 failed=3 ' "$tmp/out" \
    || fail "remote results gave the wrong outcome: $(grep FM_TEST_SUMMARY "$tmp/out")"
  [ -z "$(find "$remote_home/fm-test-remote" -mindepth 1 -maxdepth 1 ! -name .slots)" ] || fail 'the remote copy outlived its run'

  # A saturated host must not redirect more tests to a busy desktop.
  mkdir "$tmp/sender"
  cat >"$tmp/sender/sitecustomize.py" <<PYTHON
import os
os.getloadavg = lambda: (100000, 100000, 100000) if os.path.exists("$tmp/sender-overload") else (0, 0, 0)
PYTHON
  : >"$tmp/overload"
  : >"$tmp/sender-overload"
  (cd "$repo" && PYTHONPATH="$tmp/sender" PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$config" FM_TEST_REMOTE=1 \
      bin/fm-test-run.sh tests/fm-remote-pass.test.sh) >"$tmp/out" 2>"$tmp/err" \
    || fail "both machines busy: $(cat "$tmp/err")"
  grep -q '^ok - pass ran in .*/fm-test-remote/' "$tmp/out" || fail 'busy desktop inherited an overloaded host run'
  ! grep -q '^FM_TEST_REMOTE_REPEAT ' "$tmp/err" || fail 'busy desktop received a duplicate run'
  rm -f "$tmp/sender-overload"
  (cd "$repo" && PYTHONPATH="$tmp/sender" PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$config" FM_TEST_REMOTE=1 \
      bin/fm-test-run.sh tests/fm-remote-pass.test.sh) >"$tmp/out" 2>"$tmp/err" \
    || fail "a saturated-host fallback failed: $(cat "$tmp/err")"
  grep -q '^FM_TEST_REMOTE_REPEAT .* exit=98' "$tmp/err" || fail 'overloaded remote host was not declined'
  grep '^ok - pass ran in' "$tmp/out" | grep -vq 'fm-test-remote/' || fail 'overloaded host did not fall back locally'
  rm -f "$tmp/overload"

  # Real incident (8 Dec): every suite bound for the host first waited for one
  # of this machine's two slots, so under load the host sat idle. Such a suite
  # no longer waits for a local slot, and what it leaves running does not keep
  # the host's slot.
  cat >"$repo/tests/fm-remote-leaves-child.test.sh" <<SH
#!/usr/bin/env bash
sleep 30 >/dev/null 2>&1 &
echo "\$!" > "$tmp/leftover.pid"
echo "ok - left a child in \$PWD"
SH
  python3 - "$tmp" >"$tmp/held" <<'PY' &
import fcntl, os, sys, time
fds = []
for slot in range(1, 65):
    fd = os.open(os.path.join(sys.argv[1], f"firstmate-test-{os.getuid()}-{slot}.lock"), os.O_CREAT | os.O_RDWR, 0o600)
    fcntl.flock(fd, fcntl.LOCK_EX)
    fds.append(fd)
print("held", flush=True)
time.sleep(120)
PY
  holder=$!
  for _ in $(seq 1 100); do [ -s "$tmp/held" ] && break; sleep 0.1; done
  [ -s "$tmp/held" ] || fail 'hold every local test slot'
  # Even a quiet CPU cannot accept an overloaded host's work when every
  # sender slot is in use. No sender reservation may delay the remote run.
  : > "$tmp/overload"
  (cd "$repo" && PYTHONPATH="$tmp/sender" PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$config" FM_TEST_REMOTE=1 \
      bin/fm-test-run.sh tests/fm-remote-leaves-child.test.sh) >"$tmp/out" 2>"$tmp/err" &
  waited=$!
  for _ in $(seq 1 600); do kill -0 "$waited" 2>/dev/null || break; sleep 0.1; done
  if kill -0 "$waited" 2>/dev/null; then
    kill "$waited" "$holder" 2>/dev/null
    fail 'a suite bound for the remote host waited for a local test slot'
  fi
  kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null || :
  wait "$waited" || fail "the remote run with every local slot taken failed: $(cat "$tmp/out" "$tmp/err")"
  rm -f "$tmp/overload"
  ! grep -q 'FM_TEST_REMOTE_REPEAT ' "$tmp/err" || fail 'a low-load sender inherited work without a slot'
  grep -q '^ok - left a child in .*/fm-test-remote/' "$tmp/out" || fail "the suite did not run on the host: $(cat "$tmp/out")"
  python3 - "$tmp/remote-locks" <<'PY' || fail "a suite's leftover child kept the host's slot"
import fcntl, os, sys
names = [name for name in os.listdir(sys.argv[1]) if name.endswith(".lock")]
assert names, "no host slot was used"
for name in names:
    fd = os.open(os.path.join(sys.argv[1], name), os.O_RDWR)
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
PY
  kill "$(cat "$tmp/leftover.pid")" 2>/dev/null || :

  # A checkout with no home config, as a worker's, finds the user's.
  mkdir -p "$tmp/xdg/firstmate" "$tmp/empty-config"
  cp "$config/test-remote" "$tmp/xdg/firstmate/test-remote"
  (cd "$repo" && PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$tmp/empty-config" XDG_CONFIG_HOME="$tmp/xdg" FM_TEST_REMOTE=1 \
      bin/fm-test-run.sh tests/fm-remote-pass.test.sh) >"$tmp/out" 2>"$tmp/err" \
    || fail "a run with the user's host failed: $(cat "$tmp/err")"
  grep -q '^ok - pass ran in .*/fm-test-remote/' "$tmp/out" || fail "the user's remote test host was not used: $(cat "$tmp/out")"

  : >"$tmp/ssh.log"
  (cd "$repo" && PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$config" FM_TEST_REMOTE=0 \
      bin/fm-test-run.sh tests/fm-remote-pass.test.sh) >"$tmp/out" 2>"$tmp/err" \
    || fail "a local run failed: $(cat "$tmp/err")"
  [ ! -s "$tmp/ssh.log" ] || fail 'FM_TEST_REMOTE=0 still reached the remote host'

  touch "$tmp/unreachable"
  (cd "$repo" && PATH="$fakebin:$PATH" FM_CONFIG_OVERRIDE="$config" FM_TEST_REMOTE=1 \
      bin/fm-test-run.sh tests/fm-remote-pass.test.sh) >"$tmp/out" 2>"$tmp/err" \
    || fail "an unreachable host failed the run: $(cat "$tmp/err")"
  grep -q 'remote test host unavailable' "$tmp/err" || fail "an unreachable host was not reported: $(cat "$tmp/err")"
  grep '^ok - pass ran in' "$tmp/out" | grep -vq 'fm-test-remote/' || fail 'an unreachable host did not keep the suite local'
  rm -f "$tmp/unreachable"

  PATH="$fakebin:$PATH" bash "$repo/bin/fm-test-remote.sh" prepare "$config/test-remote" "$repo" stop-run \
    || fail 'remote copy for the stop check'
  PATH="$fakebin:$PATH" bash "$repo/bin/fm-test-remote.sh" run "$config/test-remote" stop-run tests/fm-remote-long.test.sh \
    >/dev/null 2>&1 &
  waited=$!
  remote_stop="$remote_home/fm-test-remote/stop-run"
  for _ in $(seq 1 150); do
    [ -f "$remote_stop/started" ] && break
    kill -0 "$waited" 2>/dev/null || break
    sleep 0.1
  done
  kill -TERM "$waited" 2>/dev/null
  wait "$waited" 2>/dev/null || :
  [ -f "$remote_stop/started" ] || fail 'the remote stop fixture never started'
  suite_root=$(cat "$remote_stop/suite-root")
  [ -n "$suite_root" ] || fail 'the attached suite lacked a private root'
  for _ in $(seq 1 100); do
    [ -s "$remote_stop/stopped" ] && [ ! -e "$suite_root" ] && break
    sleep 0.1
  done
  [ -s "$remote_stop/stopped" ] || fail 'a suite kept running on the host after its local wrapper ended'
  [ ! -e "$suite_root" ] || fail 'the suite root outlived its attached run'

  # A real host starts from its own environment, so only what the run passes
  # reaches the suite: its selectors and live-test opt-out.
  cat >"$repo/tests/fm-remote-env.test.sh" <<'SH'
#!/usr/bin/env bash
[ -d "$FM_HOME/state" ] && [ "$FM_HOME" = "${TMPDIR%/tmp}/home" ] || exit 1
echo "ok - only=${FM_TEST_ONLY:-unset} part=${FM_DEMO_TEST_PART:-unset} suite=${FM_TEST_SUITE_PART:-unset} case=${FM_PROJECT_CAPACITY_CASE:-unset} home=private live=${FM_LIVE:-unset}"
SH
  cat >"$fakebin/ssh" <<SH
#!/usr/bin/env bash
while [ "\$#" -gt 2 ]; do shift; done
exec env -i HOME="$remote_home" PATH="\$PATH" FM_TEST_LOCK_DIR="$tmp/remote-locks" PYTHONPATH="$fakebin" bash -c "\$2"
SH
  chmod +x "$fakebin/ssh"
  PATH="$fakebin:$PATH" bash "$repo/bin/fm-test-remote.sh" prepare "$config/test-remote" "$repo" env-run \
    || fail 'remote copy for the selector check'
  out=$(PATH="$fakebin:$PATH" FM_LIVE=0 FM_TEST_ONLY=test_one FM_DEMO_TEST_PART=2 FM_TEST_SUITE_PART=3 FM_PROJECT_CAPACITY_CASE=replay-matrix FM_HOME=/local/home \
    bash "$repo/bin/fm-test-remote.sh" run "$config/test-remote" env-run tests/fm-remote-env.test.sh) \
    || fail "the selector run failed: $out"
  [ "$out" = 'ok - only=test_one part=2 suite=3 case=replay-matrix home=private live=0' ] \
    || fail "a remote suite did not receive exactly its case selectors: $out"
  out=$(PATH="$fakebin:$PATH" FM_LIVE=1 \
    bash "$repo/bin/fm-test-remote.sh" run "$config/test-remote" env-run tests/fm-remote-env.test.sh) \
    || fail "the live permission probe failed: $out"
  case "$out" in
    *' home=private live=unset') ;;
    *) fail "the sender enabled live tests on another host: $out" ;;
  esac
  pass "the attached suite preserves selectors and the live opt-out without granting live access"
  fm_test_remove_tree "$tmp"
  pass "a remote test host runs suites first without a local slot, admits them by its own CPUs, keeps its verdicts, repeats only a run without one, and stops with its wrapper"
}

if [ "${FM_TEST_ONLY:-}" = test_remote_test_host ]; then
  unset FM_TEST_ONLY
  test_remote_test_host
  exit 0
fi

test_aggregate_json() {
  local tmp a b
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-aggjson.XXXXXX")
  cat >"$tmp/a.json" <<'JSON'
{
  "run_id": "a",
  "selection": "lane=portable-parallel-1",
  "started_at": "2026-07-22T00:00:00Z",
  "finished_at": "2026-07-22T00:01:00Z",
  "summary": {"total": 1, "failed": 0, "skipped_gate": 0, "duration_ms": 1000},
  "scripts": [{"path": "tests/a.test.sh", "family": "pure-contract-unit", "duration_ms": 1000, "exit": 0, "gate_skip": false}]
}
JSON
  cat >"$tmp/b.json" <<'JSON'
{
  "run_id": "b",
  "selection": "lane=portable-serial",
  "started_at": "2026-07-22T00:00:00Z",
  "finished_at": "2026-07-22T00:02:00Z",
  "summary": {"total": 2, "failed": 1, "skipped_gate": 0, "duration_ms": 2000},
  "scripts": [
    {"path": "tests/b.test.sh", "family": "afk", "duration_ms": 1500, "exit": 1, "gate_skip": false},
    {"path": "tests/c.test.sh", "family": "afk", "duration_ms": 500, "exit": 0, "gate_skip": false}
  ]
}
JSON
  out=$("$RUNNER" --aggregate-json "$tmp/out.json" "$tmp/a.json" "$tmp/b.json")
  assert_contains "$out" "FM_TEST_AGGREGATE lanes=2 total=3 failed=1" "aggregate summary line"
  python3 -c '
import json,sys
doc=json.load(open(sys.argv[1]))
assert doc["kind"]=="aggregate"
assert doc["summary"]["lanes"]==2
assert doc["summary"]["total"]==3
assert doc["summary"]["failed"]==1
assert doc["summary"]["critical_path_duration_ms"]==2000
assert len(doc["scripts"])==3
' "$tmp/out.json" || { fm_test_remove_tree "$tmp"; fail "aggregate JSON shape wrong"; }
  fm_test_remove_tree "$tmp"
  pass "aggregate-json merges lane timing artifacts"
}

test_host_test_slots() {
  python3 - "$RUNNER" <<'PYTEST' || fail "host test slots did not wait and release"
import fcntl
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

lock_dir = tempfile.TemporaryDirectory()
fds = []
for slot in (1, 2):
    fd = os.open(os.path.join(lock_dir.name, f"firstmate-test-{os.getuid()}-{slot}.lock"), os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        fds.append(fd)
    except BlockingIOError:
        os.close(fd)
assert fds, "no test slot available for fixture"
with tempfile.TemporaryDirectory() as tmp:
    fakebin = os.path.join(tmp, "bin")
    os.mkdir(fakebin)
    for name, body in {
        "uname": 'echo "$TEST_OS"',
        "getconf": 'echo "$TEST_CPUS"',
        "awk": 'if [ "$2" = /proc/meminfo ]; then echo "$TEST_MEM_KB"; else exec "' + shutil.which("awk") + '" "$@"; fi',
        "sysctl": 'case "$2" in hw.memsize) echo 8589934592 ;; kern.memorystatus_level) echo 50 ;; esac',
    }.items():
        path = os.path.join(fakebin, name)
        with open(path, "w") as out:
            out.write("#!/bin/sh\n" + body + "\n")
        os.chmod(path, 0o755)
    fixture = os.path.join(tmp, "fixture.test.sh")
    with open(fixture, "w") as out:
        out.write("#!/usr/bin/env bash\nexit 0\n")
    env = os.environ.copy()
    env.update(PATH=fakebin + os.pathsep + env["PATH"], TEST_OS="unknown", TEST_MEM_KB="3145728", TEST_CPUS="4")
    env["FM_TEST_LOCK_DIR"] = lock_dir.name
    env.pop("FM_TEST_HOST_LOCKED", None)
    env.pop("FM_TEST_SKIP_HOST_LOCK", None)
    with tempfile.TemporaryFile(mode="w+") as log:
        proc = subprocess.Popen(["bash", sys.argv[1], fixture], stdout=log, stderr=log, env=env)
        waiting = []
        try:
            deadline = time.monotonic() + 20
            while time.monotonic() < deadline:
                log.seek(0)
                if "waiting for host test slots held by PIDs" in log.read():
                    break
                assert proc.poll() is None, "runner exited without waiting"
                time.sleep(0.1)
            else:
                raise AssertionError("no waiting message")
            assert proc.poll() is None
            source = Path(sys.argv[1]).resolve().parent.parent
            copy = Path(tmp) / "independent-copy"
            (copy / "bin").mkdir(parents=True)
            (copy / "tests").mkdir()
            for relative in ("bin/fm-test-run.sh", "bin/fm-timeout-lib.sh", "bin/fm_test_slots.py", "tests/git-config-helpers.sh", "tests/fm-test-home.sh"):
                shutil.copy2(source / relative, copy / relative)
            tests = ["tests/fm-brief.test.sh", "tests/fm-composer-lib.test.sh"]
            for test in tests:
                shutil.copy2(fixture, copy / test)
            copy_tmp = copy / "tmp"
            copy_tmp.mkdir()
            copy_env = dict(env, FM_HOME=str(copy), TMPDIR=str(copy_tmp), FM_TEST_HOST_LOCKED="1")
            copy_env.pop("FM_TEST_SLOT_TOKEN", None)
            copy_log = copy / "run.log"
            with copy_log.open("w") as output:
                waiting.append(subprocess.Popen(
                    ["bash", str(copy / "bin/fm-test-run.sh"), "--jobs", "2", *tests],
                    cwd=copy, env=copy_env, stdout=output, stderr=output,
                ))
            waiting.append(subprocess.Popen(["bash", sys.argv[1], fixture], env=env,
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
            deadline = time.monotonic() + 20
            while True:
                output = copy_log.read_text()
                assert waiting[0].poll() is None, "independent runner bypassed the occupied host slots"
                assert "FM_TEST_BEGIN " not in output, "independent runner reported starting without a slot"
                demand = {record.split()[0] for path in Path(lock_dir.name).glob(
                    f"firstmate-test-{os.getuid()}-run-*") if (record := path.read_text()).strip()}
                if demand == {str(child.pid) for child in [proc, *waiting]} and "waiting for host test slots" in output:
                    break
                assert time.monotonic() < deadline, "three live runs did not register demand"
                time.sleep(0.1)
            home = Path(tmp)
            for subdir in ("data", "state", "config"):
                (home / subdir).mkdir()
            budgets = Path(sys.argv[1]).with_name("fm-budgets.py")
            report_env = dict(env, FM_HOME=tmp, FM_STATE_OVERRIDE=str(home / "state"),
                              FM_CONFIG_OVERRIDE=str(home / "config"), FM_DATA_OVERRIDE=str(home / "data"),
                              FM_DIAGNOSTICS_HOME=str(home / "diag"), FM_BUDGETS="1")
            subprocess.run([sys.executable, str(budgets), "check"], env=report_env,
                           stdout=subprocess.DEVNULL, check=True, timeout=15)
            alarm = home / "state/budget-operational-progress.budget-alarm"
            assert "3 test runs for 2 host test slots" in alarm.read_text(), "slot pressure did not reach budgets"
            for fd in fds:
                os.close(fd)
            fds.clear()
            result = proc.wait(timeout=20)
            log.seek(0)
            assert result == 0, log.read()
            assert all(child.wait(timeout=20) == 0 for child in waiting)
            assert copy_log.read_text().count("FM_TEST_BEGIN ") == len(tests)
        finally:
            for child in [proc, *waiting]:
                if child.poll() is None:
                    child.kill()
                    child.wait()
            for fd in fds:
                os.close(fd)
    # Four cores admit no third script, even with abundant memory.
    for system in ("Linux", "Darwin"):
        env.update(TEST_OS=system, TEST_MEM_KB="8388608", TEST_CPUS="4")
        held = []
        for slot in (1, 2):
            fd = os.open(os.path.join(lock_dir.name, f"firstmate-test-{os.getuid()}-{slot}.lock"), os.O_RDWR)
            fcntl.flock(fd, fcntl.LOCK_EX)
            held.append(fd)
        with tempfile.TemporaryFile(mode="w+") as log:
            proc = subprocess.Popen(["bash", sys.argv[1], fixture], stdout=log, stderr=log, env=env)
            try:
                deadline = time.monotonic() + 30
                while time.monotonic() < deadline:
                    log.seek(0)
                    if "waiting for host test slots" in log.read():
                        break
                    assert proc.poll() is None, f"{system}: third script bypassed the two-slot limit"
                    time.sleep(0.1)
                else:
                    raise AssertionError(f"{system}: no admission wait observed")
            finally:
                for fd in held: os.close(fd)
                assert proc.wait(timeout=30) == 0
    env["TEST_CPUS"] = "8"
    # With eight cores and the first two slots occupied, both probes admit a third.
    for slot in (1, 2):
        fd = os.open(os.path.join(lock_dir.name, f"firstmate-test-{os.getuid()}-{slot}.lock"), os.O_RDWR)
        fcntl.flock(fd, fcntl.LOCK_EX)
        fds.append(fd)
    try:
        for system in ("Linux", "Darwin"):
            env["TEST_OS"] = system
            subprocess.run(["bash", sys.argv[1], fixture], stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, env=env, check=True, timeout=20)
        # The outer runner holds the third slot; its child must inherit it.
        with open(fixture, "w") as out:
            out.write('bash "$RUNNER_PATH" "$INNER_FIXTURE"\n')
        inner = os.path.join(tmp, "inner.test.sh")
        with open(inner, "w") as out:
            out.write("exit 0\n")
        env.update(TEST_OS="Linux", TEST_MEM_KB="2097152", RUNNER_PATH=sys.argv[1], INNER_FIXTURE=inner)
        subprocess.run(["bash", sys.argv[1], fixture], stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL, env=env, check=True, timeout=20)
    finally:
        for fd in fds:
            os.close(fd)
        fds.clear()
    with open(fixture, "w") as out:
        out.write('sleep 60 </dev/null >/dev/null 2>&1 &\necho $! > "$PIDFILE"\n')
    env["PIDFILE"] = os.path.join(tmp, "pid")
    subprocess.run(["bash", sys.argv[1], fixture], stdout=subprocess.DEVNULL,
                   stderr=subprocess.DEVNULL, env=env, check=True, timeout=20)
    pid = int(open(env["PIDFILE"]).read())
    try:
        fd = os.open(os.path.join(lock_dir.name, f"firstmate-test-{os.getuid()}-1.lock"), os.O_RDWR)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        finally:
            os.close(fd)
    finally:
        os.kill(pid, 15)
PYTEST
  pass "host slots wait and resume after release"
}

test_host_test_budget_spans_runs() {
  local tmp repo runner evidence fake_bin s max_seen pid1 pid2 rc1 rc2
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-budget.XXXXXX")
  repo="$tmp/repo"
  runner="$repo/bin/fm-test-run.sh"
  evidence="$tmp/evidence"
  fake_bin="$tmp/fake-bin"
  mkdir -p "$repo/bin" "$repo/tests" "$evidence" "$fake_bin" "$tmp/locks"
  cp "$RUNNER" "$runner"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$ROOT/bin/fm_test_slots.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$ROOT/tests/fm-test-home.sh" "$repo/tests/"
  # Four CPUs and ample memory make the machine budget two slots.
  printf '#!/bin/sh\necho Linux\n' >"$fake_bin/uname"
  printf '#!/bin/sh\necho 4\n' >"$fake_bin/getconf"
  # shellcheck disable=SC2016 # the fake awk expands its own arguments
  printf '#!/bin/sh\nif [ "$2" = /proc/meminfo ]; then echo 8388608; else exec "%s" "$@"; fi\n' \
    "$(command -v awk)" >"$fake_bin/awk"
  chmod +x "$fake_bin/uname" "$fake_bin/getconf" "$fake_bin/awk"
  # Each fixture waits for a partner so concurrency is observed rather than
  # assumed, then records how many fixtures were running at that moment.
  for s in fm-brief fm-composer-lib fm-lint fm-supervision-instructions; do
    cat >"$repo/tests/$s.test.sh" <<'SH'
#!/usr/bin/env bash
running() { find "$BUDGET_EVIDENCE" -name 'active.*' | wc -l | tr -d ' '; }
touch "$BUDGET_EVIDENCE/active.$$"
waited=0
while [ "$(running)" -lt 2 ] && [ "$waited" -lt 200 ]; do sleep 0.05; waited=$((waited + 1)); done
sleep 0.5
running >>"$BUDGET_EVIDENCE/counts"
rm -f "$BUDGET_EVIDENCE/active.$$"
echo "ok - budget fixture"
SH
    chmod +x "$repo/tests/$s.test.sh"
  done
  (
    cd "$repo"
    export PATH="$fake_bin:$PATH" BUDGET_EVIDENCE="$evidence" FM_TEST_LOCK_DIR="$tmp/locks"
    unset FM_TEST_HOST_LOCKED FM_TEST_SKIP_HOST_LOCK
    bash "$runner" --jobs 2 tests/fm-brief.test.sh tests/fm-composer-lib.test.sh >"$tmp/out1" 2>&1 &
    pid1=$!
    bash "$runner" --jobs 2 tests/fm-lint.test.sh tests/fm-supervision-instructions.test.sh >"$tmp/out2" 2>&1 &
    pid2=$!
    rc1=0; wait "$pid1" || rc1=$?
    rc2=0; wait "$pid2" || rc2=$?
    [ "$rc1" -eq 0 ] && [ "$rc2" -eq 0 ]
  ) || { cat "$tmp/out1" "$tmp/out2"; rm -rf "$tmp"; fail "budgeted concurrent runs failed"; }
  [ "$(wc -l <"$evidence/counts" | tr -d ' ')" -eq 4 ] \
    || { cat "$tmp/out1" "$tmp/out2"; rm -rf "$tmp"; fail "expected 4 fixture records"; }
  max_seen=$(sort -n "$evidence/counts" | tail -1)
  [ "$max_seen" -eq 2 ] \
    || { cat "$evidence/counts"; rm -rf "$tmp"; fail "two runs with --jobs 2 on a two-slot machine ran $max_seen scripts at once, expected exactly 2"; }
  # A nested parallel runner may reuse the parent's one slot only once.
  cat >"$repo/tests/fm-lint.test.sh" <<'SH'
#!/usr/bin/env bash
exec bash "$NESTED_RUNNER" --jobs 2 tests/fm-brief.test.sh tests/fm-composer-lib.test.sh
SH
  for s in fm-brief fm-composer-lib fm-supervision-instructions; do
    cat >"$repo/tests/$s.test.sh" <<'SH'
#!/usr/bin/env bash
touch "$BUDGET_EVIDENCE/active.$BASHPID"
while [ ! -e "$BUDGET_EVIDENCE/release" ]; do sleep 0.1; done
SH
  done
  python3 - "$repo" "$fake_bin" "$evidence" "$tmp/locks" <<'PYTEST' || fail "nested runners exceeded host test slots"
import os, pathlib, subprocess, sys, time
repo, fake, evidence, locks = map(pathlib.Path, sys.argv[1:])
env = dict(os.environ, PATH=str(fake) + os.pathsep + os.environ["PATH"],
           BUDGET_EVIDENCE=str(evidence), FM_TEST_LOCK_DIR=str(locks),
           NESTED_RUNNER=str(repo / "bin/fm-test-run.sh"))
for name in ("FM_TEST_HOST_LOCKED", "FM_TEST_SLOT_TOKEN", "FM_TEST_SKIP_HOST_LOCK"):
    env.pop(name, None)
for path in evidence.glob("active.*"):
    path.unlink()
processes = [subprocess.Popen(["bash", env["NESTED_RUNNER"], test], cwd=repo,
                             env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
             for test in ("tests/fm-lint.test.sh", "tests/fm-supervision-instructions.test.sh")]
try:
    for _ in range(300):
        active = len(list(evidence.glob("active.*")))
        if active >= 3 or (active >= 2 and
                len(list(locks.glob("firstmate-test-*-run-*"))) >= 4):
            break
        time.sleep(0.1)
    else:
        raise AssertionError("two tests never started")
    time.sleep(1)
    assert len(list(evidence.glob("active.*"))) == 2, "more than two tests ran"
finally:
    (evidence / "release").touch()
    for process in processes:
        try:
            assert process.wait(timeout=30) == 0
        except subprocess.TimeoutExpired:
            process.terminate()
            process.wait()
            raise
PYTEST
  rm -rf "$tmp"
  pass "machine test budget bounds scripts across simultaneous runs"
}

# A slot holder that is a child of the shell running a suite turns any wait in
# that shell into a hang: a wait whose child was already reaped blocks on the
# holder, which in turn waits for that shell to exit. Holders must be detached.
test_host_slot_holder_is_detached_from_waiting_shells() {
  local tmp repo runner s
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-holder.XXXXXX")
  repo="$tmp/repo"
  runner="$repo/bin/fm-test-run.sh"
  mkdir -p "$repo/bin" "$repo/tests" "$tmp/locks"
  cp "$RUNNER" "$runner"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$ROOT/bin/fm_test_slots.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$ROOT/tests/fm-test-home.sh" "$repo/tests/"
  for s in fm-brief fm-composer-lib fm-lint; do
    cat >"$repo/tests/$s.test.sh" <<'SH'
#!/usr/bin/env bash
# Only the runner's own shells wait for suites; an outer subreaper may adopt holders.
ancestors=" " pid=$$
while [ -n "$pid" ] && [ "$pid" -gt 1 ]; do
  case "$(ps -ww -o args= -p "$pid")" in *fm-test-run.sh*) ancestors="$ancestors$pid " ;; esac
  pid=$(ps -o ppid= -p "$pid" | tr -d ' ')
done
[ "$ancestors" != " " ] || { echo "not ok - no runner shell among the suite's ancestors"; exit 1; }
ps -ww -A -o ppid= -o args= | while read -r ppid args; do
  case "$ancestors" in *" $ppid "*) ;; *) continue ;; esac
  case "$args" in *firstmate-test-*) echo "not ok - slot holder is a child of suite ancestor $ppid"; exit 1 ;; esac
done || exit 1
echo "ok - slot holder detached"
SH
    chmod +x "$repo/tests/$s.test.sh"
  done
  (
    cd "$repo"
    unset FM_TEST_HOST_LOCKED FM_TEST_SKIP_HOST_LOCK
    FM_TEST_LOCK_DIR="$tmp/locks" bash "$runner" tests/fm-lint.test.sh >"$tmp/serial" 2>&1 \
      && FM_TEST_LOCK_DIR="$tmp/locks" bash "$runner" --jobs 2 tests/fm-brief.test.sh \
        tests/fm-composer-lib.test.sh >"$tmp/concurrent" 2>&1
  ) || { cat "$tmp/serial" "$tmp/concurrent" 2>/dev/null; rm -rf "$tmp"; fail "a slot holder was a child of a shell that waits for suites"; }
  rm -rf "$tmp"
  pass "slot holders are detached from the serial and concurrent shells that wait for suites"
}

test_heavy_sessions() {
  python3 - "$ROOT" <<'PYTEST' || fail "heavy-session serialization contract failed"
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time

root = Path(sys.argv[1])
wrapper = str(root / "bin/fm-heavy-run.sh")
with tempfile.TemporaryDirectory() as tmp:
    lab = Path(tmp)
    env = dict(os.environ, FM_HEAVY_LOCK_DIR=tmp, FM_TEST_SKIP_HOST_LOCK="1", FM_LIVE="0")
    for key in ("FM_HEAVY_HOST_LOCKED", "FM_HEAVY_SKIP_HOST_LOCK"):
        env.pop(key, None)
    processes = []
    def launch(command, name):
        log = open(lab / name, "w")
        proc = subprocess.Popen(command, env=env, stdout=log, stderr=log)
        log.close()
        processes.append(proc)
        return proc
    def until(predicate):
        deadline = time.monotonic() + 15
        while not predicate():
            assert time.monotonic() < deadline, "condition timed out"
            time.sleep(0.05)
    try:
        # Hold the slot through the public command interface, as a browser walk
        # would. The nested wrapper must share that session rather than wait.
        held = lab / "held"
        release = lab / "release"
        holder = launch(["bash", wrapper, "bash", wrapper, "bash", "-c",
                         'touch "$1"; while [ ! -e "$2" ]; do sleep 0.1; done',
                         "_", str(held), str(release)], "holder.log")
        until(held.exists)
        # Independent checkout roots and temporary directories must still use
        # the same host slot; no real harness or Herdr resource is opened.
        runners = []
        for i, name in enumerate(("fm-codex-activity-live-e2e.test.sh",
                                  "fm-bearings-board-lavish-live-e2e.test.sh")):
            repo = lab / str(i)
            (repo / "bin").mkdir(parents=True)
            (repo / "tests").mkdir()
            for script in ("fm-test-run.sh", "fm-heavy-run.sh", "fm-timeout-lib.sh"):
                shutil.copy(root / "bin" / script, repo / "bin" / script)
            shutil.copy(root / "tests/git-config-helpers.sh", repo / "tests")
            shutil.copy(root / "tests/fm-test-home.sh", repo / "tests")
            (repo / "tmp").mkdir()
            marker = lab / f"ran-{i}"
            (repo / "tests" / name).write_text(f'touch "{marker}"\nsleep 0.2\n')
            env["TMPDIR"] = str(repo / "tmp")
            runners.append(launch(["bash", str(repo / "bin/fm-test-run.sh"),
                                   "tests/" + name], f"runner-{i}.log"))
        until(lambda: all("waiting for heavy session held by PID" in
                          (lab / f"runner-{i}.log").read_text() for i in range(2)))
        for i in range(2):
            log = (lab / f"runner-{i}.log").read_text()
            assert log.count("waiting for heavy session") == 1, log
            assert "skip: FM_HEAVY_SKIP_HOST_LOCK=1" in log
            assert not (lab / f"ran-{i}").exists(), "heavy command ran while slot held"
        # The bypass and ordinary suites remain usable while a session is held.
        bypass = dict(env, FM_HEAVY_SKIP_HOST_LOCK="1")
        subprocess.run(["bash", wrapper, "true"], env=bypass, check=True, timeout=10)
        ordinary = lab / "ordinary.test.sh"
        ordinary.write_text("exit 0\n")
        subprocess.run(["bash", str(root / "bin/fm-test-run.sh"), str(ordinary)],
                       env=env, stdout=subprocess.DEVNULL, check=True, timeout=10)
        release.touch()
        assert holder.wait(timeout=15) == 0
        for i, proc in enumerate(runners):
            assert proc.wait(timeout=15) == 0, (lab / f"runner-{i}.log").read_text()
            assert (lab / f"ran-{i}").exists()
        # Preserve input and failure status, and release after a failed command.
        result = subprocess.run(["bash", wrapper, "cat"], input=b"walk input\n",
                                capture_output=True, env=env, timeout=10)
        assert result.returncode == 0 and result.stdout == b"walk input\n", result
        result = subprocess.run(["bash", wrapper, "bash", "-c", "exit 7"], env=env, timeout=10)
        assert result.returncode == 7
        # Background services cannot retain the wrapper's descriptor after the
        # walkthrough exits. The fixture cleans up its own disposable service.
        pidfile = lab / "background-pid"
        subprocess.run(["bash", wrapper, "bash", "-c",
                        'sleep 60 </dev/null >/dev/null 2>&1 & echo $! > "$1"',
                        "_", str(pidfile)], env=env, check=True, timeout=10)
        try:
            subprocess.run(["bash", wrapper, "true"], env=env, check=True, timeout=10)
        finally:
            os.kill(int(pidfile.read_text()), signal.SIGTERM)
    finally:
        release.touch()
        for proc in processes:
            if proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=15)
PYTEST
  pass "heavy sessions serialize across worktrees; bypass, nesting, stdin and exit release work"
}

test_job_remote_admission() {
  python3 - "$ROOT" <<'PYTEST' || fail 'job admission did not follow the suite execution host'
import json, os, pathlib, shutil, signal, subprocess, sys, tempfile, time

root = pathlib.Path(sys.argv[1])
with tempfile.TemporaryDirectory() as tmp:
    base = pathlib.Path(tmp)
    repo, config = base / 'repo', base / 'config'
    (repo / 'bin').mkdir(parents=True)
    (repo / 'tests').mkdir()
    config.mkdir()
    for name in ('fm-test-run.sh', 'fm-governor.py', 'fm_governor.py', 'fm_owned_wait.py',
                 'fm_test_slots.py', 'fm-timeout-lib.sh'):
        shutil.copy(root / 'bin' / name, repo / 'bin' / name)
    if os.environ.get('FM_TEST_GOVERNOR_BASE'):
        shutil.copy(os.environ['FM_TEST_GOVERNOR_BASE'], repo / 'bin/fm_governor.py')
    for name in ('git-config-helpers.sh', 'fm-test-home.sh'):
        shutil.copy(root / 'tests' / name, repo / 'tests' / name)
    (repo / 'bin/fm-test-remote.sh').write_text('''#!/bin/bash
case "$1" in
  prepare|cleanup) exit 0 ;;
  run) [ "${FM_FAKE_REMOTE_FAIL:-0}" = 0 ] || exit 1; echo 'ok - remote fixture'; exit 0 ;;
esac
exit 1
''')
    (repo / 'tests/fm-fixture.test.sh').write_text('#!/bin/bash\necho "ok - local fixture"\n')
    (config / 'test-remote').write_text('fixture\n')
    fixture = base / 'fixture.json'
    hw = {'cores': 4, 'memory': 8 * 2**30, 'swap': 0}
    def sample(outside, runnable):
        fixture.write_text(json.dumps({'hardware': hw, 'sample': {'outside': outside, 'runnable': runnable,
            'available': 4 * 2**30, 'swapin': 0, 'psi_some': None, 'psi_full': None, 'pressure_level': 1}}))
    sample(0, 0.5)
    env = dict(os.environ, FM_USAGE_PROFILE='occasional', FM_GOVERNOR_DIR=str(base / 'pool'),
               FM_GOVERNOR_FIXTURE=str(fixture), FM_GOVERNOR_TIME_SCALE='0.1',
               FM_CONFIG_OVERRIDE=str(config), FM_TEST_LOCK_DIR=str(base / 'locks'), FM_LIVE='0')
    # This is a fresh job with its own --owner. A nested runner normally
    # inherits the outer task, which would hide the fixture's queued unit.
    for key in ('FM_GOVERNOR_UNIT', 'FM_TEST_HOST_LOCKED', 'FM_TEST_SLOT_TOKEN', 'FM_TEST_SKIP_HOST_LOCK',
                'FM_TEST_REMOTE', 'FM_LOAD_ROOT_TASK'):
        env.pop(key, None)
    (base / 'locks').mkdir()
    cli = str(repo / 'bin/fm-governor.py')
    marker = base / 'started'
    busy = ('import pathlib,time; pathlib.Path(%r).touch(); end=time.monotonic()+120\n'
            'while time.monotonic()<end:\n t=time.monotonic()+0.05\n while time.monotonic()<t: pass\n time.sleep(0.05)') % str(marker)
    holder = subprocess.Popen([sys.executable, cli, 'run', 'test', '--', sys.executable, '-c', busy],
                              env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    children = [holder]
    def wait_for(predicate, what, seconds=30):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            observed = predicate()
            if observed: return observed
            time.sleep(0.1)
        raise AssertionError('timed out waiting for ' + what)
    def units():
        folder = base / 'pool/units'
        records = []
        for path in folder.glob('*.json'):
            try: records.append(json.loads(path.read_text()))
            except (OSError, ValueError): pass
        return records
    def launch(extra):
        cmd = [sys.executable, cli, 'run', 'job', '--owner', 'fixture', '--', 'env', *extra,
               'bash', str(repo / 'bin/fm-test-run.sh'), 'tests/fm-fixture.test.sh']
        proc = subprocess.Popen(cmd, cwd=repo, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                text=True, start_new_session=True)
        children.append(proc)
        return proc
    try:
        wait_for(marker.exists, 'busy holder')
        sample(4, 12)
        # A full sender can still submit. The receiving host owns admission
        # there and the sender must govern a local retry exactly once.
        status = [sys.executable, cli, 'status']
        # The holder starts under the calm sample. A status call in the
        # same controller tick can legitimately return that earlier sample.
        def applied_forecast():
            report = json.loads(subprocess.check_output(status + ['--json'], env=env))
            observed = report.get('sample') or {}
            if observed.get('outside') == 4 and observed.get('runnable') == 12:
                return report['next_test']
            return None
        probe = wait_for(applied_forecast, 'contended sender sample')
        assert probe.get('scope') == 'local' and not probe['admit'], probe
        text = subprocess.check_output(status, env=env, text=True)
        assert 'next test: wait' in text and 'local suites and local retries only' in text, text
        assert 'remote host decides' in text, text
        remote = launch([])
        wait_for(lambda: remote.poll() is not None, 'remote completion')
        out, err = remote.communicate()
        assert remote.returncode == 0 and 'ok - remote fixture' in out, (out, err)
        for extra in (['FM_TEST_REMOTE=0'], ['FM_FAKE_REMOTE_FAIL=1']):
            local = launch(extra)
            wait_for(lambda: any(u.get('owner') == 'fixture' and u.get('state') == 'queued'
                                 and u.get('kind') == 'test' for u in units()), 'local test admission')
            assert local.poll() is None, 'local work ran during contention'
            assert not any(u.get('owner') == 'fixture' and u.get('kind') == 'job' for u in units()), 'double admission'
            os.killpg(local.pid, signal.SIGTERM)
            local.communicate(timeout=20)
        # A runner from before the capability query that already admits each
        # local suite keeps the remote path; one with neither stays one job.
        runner = repo / 'bin/fm-test-run.sh'
        current = runner.read_text()
        start = current.index('# The job governor asks before deferring admission')
        end = current.index('\nfi\n', start) + len('\nfi\n')
        legacy = current[:start] + current[end:]
        assert 'governor-per-suite-capability' not in legacy
        runner.write_text(legacy)
        remote = launch([])
        wait_for(lambda: remote.poll() is not None, 'legacy remote completion')
        out, err = remote.communicate()
        assert remote.returncode == 0 and 'ok - remote fixture' in out, (out, err)
        runner.write_text(legacy.replace('fm-governor.py" run test --owner', 'fm-governor.py"  run test --owner'))
        whole = launch([])
        wait_for(lambda: any(u.get('owner') == 'fixture' and u.get('kind') == 'job' and u.get('state') == 'queued'
                             for u in units()), 'whole-job admission for an unknown runner')
        assert whole.poll() is None, 'a runner of unknown contract ran during contention'
        os.killpg(whole.pid, signal.SIGTERM)
        whole.communicate(timeout=20)
        print('remote completed; forced-local and fallback remained queued as test units')
    finally:
        for proc in children:
            if proc.poll() is None:
                os.killpg(proc.pid, signal.SIGTERM)
                try: proc.wait(timeout=20)
                except subprocess.TimeoutExpired:
                    os.killpg(proc.pid, signal.SIGKILL)
                    proc.wait()
PYTEST
  pass 'Remote test jobs avoid local CPU admission; local attempts remain governed once'
}

if [ "${FM_TEST_ONLY:-}" = test_job_remote_admission ]; then
  test_job_remote_admission
  exit 0
fi
if [ "${FM_TEST_ONLY:-}" = test_slot_waiter_avoids_scanning_when_full ]; then
  test_slot_waiter_avoids_scanning_when_full
  exit 0
fi

case "${FM_TEST_SUITE_PART:-0}" in 0|1|2|3|4|5|6|7|8|9|10) ;; *) echo "invalid suite part" >&2; exit 2 ;; esac
if [ "${FM_TEST_SUITE_PART:-0}" = 0 ]; then
test_heavy_sessions
# A publication run must take the next free slot ahead of runs already waiting.
test_publish_run_takes_next_slot_first() {
  python3 - "$RUNNER" <<'PYTEST' || fail "publication run did not take the next free slot first"
import fcntl, os, subprocess, sys, tempfile, time

runner = sys.argv[1]
with tempfile.TemporaryDirectory() as tmp:
    locks = os.path.join(tmp, "locks")
    os.mkdir(locks)
    fds = []
    for slot in (1, 2):
        fd = os.open(os.path.join(locks, f"firstmate-test-{os.getuid()}-{slot}.lock"), os.O_CREAT | os.O_RDWR, 0o600)
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        fds.append(fd)
    fakebin = os.path.join(tmp, "bin")
    os.mkdir(fakebin)
    import shutil
    for name, body in {"uname": "echo Linux", "getconf": "echo 4",
                       "awk": 'if [ "$2" = /proc/meminfo ]; then echo 8388608; else exec "' + shutil.which("awk") + '" "$@"; fi'}.items():
        path = os.path.join(fakebin, name)
        with open(path, "w") as out:
            out.write("#!/bin/sh\n" + body + "\n")
        os.chmod(path, 0o755)
    order = os.path.join(tmp, "order")
    env = os.environ.copy()
    env.update(PATH=fakebin + os.pathsep + env["PATH"], FM_TEST_LOCK_DIR=locks, ORDER=order)
    env.pop("FM_TEST_HOST_LOCKED", None)
    env.pop("FM_TEST_SKIP_HOST_LOCK", None)
    env.pop("FM_TEST_PUBLISH", None)
    procs = []
    def start(name, extra):
        fixture = os.path.join(tmp, name + ".test.sh")
        with open(fixture, "w") as out:
            out.write(f"#!/usr/bin/env bash\necho {name} >>\"$ORDER\"\nsleep 1.5\n")
        log = open(os.path.join(tmp, name + ".log"), "w+")
        procs.append((subprocess.Popen(["bash", runner, *extra, fixture], stdout=log, stderr=log, env=env), log))
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            log.seek(0)
            if "waiting for host test slots" in log.read():
                return
            time.sleep(0.05)
        raise AssertionError(name + " never waited")
    try:
        for n in range(4):
            start(f"ordinary{n}", [])
        start("publish", ["--publish"])
        time.sleep(0.5)
        os.close(fds.pop())  # exactly one slot frees up
        deadline = time.monotonic() + 20
        while not os.path.exists(order) and time.monotonic() < deadline:
            time.sleep(0.05)
        first = open(order).read().split()[0]
        assert first == "publish", f"first to run was {first}, expected publish"
        os.close(fds.pop())
        for proc, _ in procs:
            assert proc.wait(timeout=60) == 0
    finally:
        for proc, _ in procs:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
        for fd in fds:
            os.close(fd)
PYTEST
  pass "publication run takes the next free slot before waiting ordinary runs"
}

# Publication priority covers all but one host slot: a publication task that
# already holds its share waits its turn, so other tasks are not starved for the
# whole length of a long publication run.
test_publish_priority_leaves_a_slot_for_other_tasks() {
  python3 - "$RUNNER" <<'PYTEST' || fail "a publication task took every host slot ahead of a waiting task"
import fcntl, os, shutil, subprocess, sys, tempfile, time

runner = sys.argv[1]
with tempfile.TemporaryDirectory() as tmp:
    locks = os.path.join(tmp, "locks")
    os.mkdir(locks)
    fds = []
    for slot in (1, 2):
        fd = os.open(os.path.join(locks, f"firstmate-test-{os.getuid()}-{slot}.lock"), os.O_CREAT | os.O_RDWR, 0o600)
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        fds.append(fd)
    fakebin = os.path.join(tmp, "bin")
    os.mkdir(fakebin)
    for name, body in {"uname": "echo Linux", "getconf": "echo 4",
                       "awk": 'if [ "$2" = /proc/meminfo ]; then echo 8388608; else exec "' + shutil.which("awk") + '" "$@"; fi'}.items():
        path = os.path.join(fakebin, name)
        with open(path, "w") as out:
            out.write("#!/bin/sh\n" + body + "\n")
        os.chmod(path, 0o755)
    order = os.path.join(tmp, "order")
    env = os.environ.copy()
    env.update(PATH=fakebin + os.pathsep + env["PATH"], FM_TEST_LOCK_DIR=locks, ORDER=order)
    for key in ("FM_TEST_HOST_LOCKED", "FM_TEST_SKIP_HOST_LOCK", "FM_TEST_PUBLISH", "FM_TEST_OWNER", "FM_TASK_ID"):
        env.pop(key, None)
    procs = []
    def start(name, owner, extra):
        fixture = os.path.join(tmp, name + ".test.sh")
        with open(fixture, "w") as out:
            out.write(f"#!/usr/bin/env bash\necho {name} >>\"$ORDER\"\nsleep 3\n")
        log = open(os.path.join(tmp, name + ".log"), "w+")
        procs.append((subprocess.Popen(["bash", runner, *extra, fixture], stdout=log, stderr=log,
                                       env=dict(env, FM_LOAD_ROOT_TASK=owner)), log))
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            log.seek(0)
            if "waiting for host test slots" in log.read():
                return
            time.sleep(0.05)
        raise AssertionError(name + " never waited")
    def ran():
        return open(order).read().split() if os.path.exists(order) else []
    def until_ran(count):
        deadline = time.monotonic() + 20
        while len(ran()) < count and time.monotonic() < deadline:
            time.sleep(0.05)
        assert len(ran()) >= count, f"only {ran()} ran"
    try:
        start("ordinary", "other-task", [])
        start("publish1", "publishing-task", ["--publish"])
        start("publish2", "publishing-task", ["--publish"])
        os.close(fds.pop())
        until_ran(1)
        assert ran()[0] == "publish1", f"first to run was {ran()}, expected publish1"
        os.close(fds.pop())
        until_ran(2)
        assert ran()[1] == "ordinary", f"second to run was {ran()}, expected the other task"
        for proc, _ in procs:
            assert proc.wait(timeout=60) == 0
        assert ran()[2] == "publish2", f"order was {ran()}"
    finally:
        for proc, _ in procs:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
        for fd in fds:
            os.close(fd)
PYTEST
  pass "publication priority leaves a host slot to another waiting task"
}

test_host_slots_follow_live_task_demand() {
  python3 - "$RUNNER" <<'PYTEST' || fail "host slot fairness or launcher lifetime regressed"
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time

runner = Path(sys.argv[1])

def until(check):
    deadline = time.monotonic() + 25
    while not check():
        assert time.monotonic() < deadline, "no expected test-runner progress"
        time.sleep(0.05)

with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    locks = root / "locks"
    locks.mkdir()
    for directory in ("config", "state", "data"):
        (root / directory).mkdir()
    for copy in ("copy a", "copy b", "copy c"):
        for path in ("bin/fm-test-run.sh", "bin/fm-timeout-lib.sh", "bin/fm_test_slots.py",
                     "tests/git-config-helpers.sh", "tests/fm-test-home.sh"):
            target = root / copy / path
            target.parent.mkdir(exist_ok=True, parents=True)
            shutil.copy2(runner.parent.parent / path, target)
    (root / "getconf").write_text("#!/bin/sh\necho 4\n")
    (root / "getconf").chmod(0o755)
    for name in ("a1", "a2", "a3", "b", "abandoned", "later"):
        (root / (name + ".test.sh")).write_text(
            f'touch "{root / (name + ".started")}"\n'
            f'while [ ! -e "{root / (name + ".release")}" ]; do sleep .05; done\n')
    env = dict(os.environ, PATH=tmp + os.pathsep + os.environ["PATH"],
               FM_HOME=tmp, FM_CONFIG_OVERRIDE=str(root / "config"), FM_TEST_LOCK_DIR=str(locks),
               FM_TEST_HOST_LOCKED="0", FM_TEST_SKIP_HOST_LOCK="0", FM_TEST_PUBLISH="0")
    children = []

    def start(name, copy, task, *more, launcher=False):
        args = ["bash", str(root / copy / "bin/fm-test-run.sh"),
                *[str(root / (n + ".test.sh")) for n in (name, *more)]]
        if launcher:
            args = ["bash", "-c", '"$@" & wait', "launcher", *args]
        with (root / (name + ".log")).open("w") as output:
            child = subprocess.Popen(args, env=dict(env, FM_LOAD_ROOT_TASK=task),
                                     cwd=root / copy, start_new_session=True,
                                     stdout=output, stderr=output)
        children.append(child)
        return child

    def started(name):
        return (root / (name + ".started")).exists()

    def waiting(name):
        return "waiting for host test slots" in (root / (name + ".log")).read_text()

    def release(name):
        (root / (name + ".release")).touch()

    try:
        first = start("a1", "copy a", "a")
        start("a2", "copy b", "a")
        until(lambda: started("a1") and started("a2"))
        start("a3", "copy a", "a")
        until(lambda: waiting("a3"))
        other = start("b", "copy c", "b")
        until(lambda: waiting("b"))
        os.killpg(other.pid, signal.SIGSTOP)
        release("a1")
        assert first.wait(timeout=25) == 0
        # If the older waiter reclaims this slot, B could starve.
        time.sleep(1)
        assert not started("a3"), "the task with an occupied slot took the free one ahead of B"
        os.killpg(other.pid, signal.SIGCONT)
        until(lambda: started("b"))
        assert not started("a3")
        for name in ("a2", "a3", "b"):
            release(name)
        assert all(child.wait(timeout=25) == 0 for child in children)

        launcher = start("abandoned", "copy a", "a", "later", launcher=True)
        until(lambda: started("abandoned"))
        launcher.kill()
        launcher.wait()
        release("later")
        release("abandoned")
        log = root / "abandoned.log"
        until(lambda: "FM_TEST_SUMMARY total=" in log.read_text())
        assert not started("later"), log.read_text()
        assert "FM_TEST_SUMMARY total=1 failed=0" in log.read_text()
        until(lambda: not list(locks.glob("firstmate-test-*-run-*")))
    finally:
        for name in ("a1", "a2", "a3", "b", "abandoned", "later"):
            release(name)
        for child in children:
            if child.poll() is None:
                os.killpg(child.pid, signal.SIGCONT)
                try:
                    child.wait(timeout=25)
                except subprocess.TimeoutExpired:
                    os.killpg(child.pid, signal.SIGTERM)
                    child.wait(timeout=25)
PYTEST
  pass "test slots favor underserved tasks and an abandoned run admits no later suite"
}

test_publish_run_takes_next_slot_first
test_publish_priority_leaves_a_slot_for_other_tasks
test_host_slots_follow_live_task_demand
test_host_test_slots
test_host_test_budget_spans_runs
test_host_slot_holder_is_detached_from_waiting_shells
test_list_all_exact_suite_coverage
test_family_selection
fi
if [ "${FM_TEST_SUITE_PART:-0}" = 1 ]; then
test_suite_home_is_confined
test_single_script_selection
test_numbered_parts_follow_their_base_suite
test_focused_base_runs_once
test_running_launcher_keeps_its_reporter
test_runner_removes_readonly_worker_roots
test_interrupted_run_stops_live_suites_before_removing_their_tmpdir
test_cancel_stops_only_the_runs_of_its_own_copy
test_cancel_registered_parallel_wait
test_changed_file_selection_is_conservative
fi
if [ "${FM_TEST_SUITE_PART:-0}" = 2 ]; then
test_task_marker_refuses_the_primary_checkout
test_changed_runner_surfaces_select_their_family
test_changed_prose_selects_audience_checks
test_shell_line_ending_policy_selects_runner_contract
test_changed_mapped_bin_selects_its_direct_readers
test_changed_dependency_selection_and_unmapped_failure
fi
if [ "${FM_TEST_SUITE_PART:-0}" = 3 ]; then
test_changed_bin_reference_selects_per_script_not_per_family
test_changed_batch_keeps_order_and_consumer_depth
test_changed_codex_activity_selects_its_subjects
test_changed_uses_bounded_automatic_concurrency
test_windows_posix_mode_emulation_does_not_fail_parallel_runs
fi
if [ "${FM_TEST_SUITE_PART:-0}" = 4 ]; then
test_script_list_uses_bounded_automatic_concurrency
test_family_proofs_run_in_separate_concurrent_phases
test_empty_selection_emits_summary
test_timing_markers_and_json
fi
if [ "${FM_TEST_SUITE_PART:-0}" = 5 ]; then
test_not_ok_propagates
test_aggregate_exit_behavior
test_gate_skip_accounting
test_gate_skip_reason_is_recorded
test_a_run_that_ran_records_no_skip_reason
fi
if [ "${FM_TEST_SUITE_PART:-0}" = 6 ]; then
test_live_guards_expect_a_capability_skip_class
test_fail_on_gate_skip_token
test_live_zero_excludes_real_herdr
test_exclude_family
fi
if [ "${FM_TEST_SUITE_PART:-0}" = 7 ]; then
test_list_scheduled_proven_isolated_uses_serial_weights
test_list_scheduled_non_lane_selections_use_serial_weights
test_portable_shard_contract
test_portable_serial_shard_lane_refusals
fi
if [ "${FM_TEST_SUITE_PART:-0}" = 8 ]; then
test_jobs_requires_proven_isolated
test_jobs_admits_a_concurrent_safe_family
test_unmapped_new_test_never_inherits_family_concurrency
test_changed_shared_fixture_selects_its_readers
fi
if [ "${FM_TEST_SUITE_PART:-0}" = 9 ]; then
test_concurrent_runs_are_ordered_longest_first
test_per_script_timeout_bounds_a_hang
test_pressure_requeues_only_the_interrupted_script
test_changed_bound_gives_slow_watcher_suites_headroom
test_every_selection_gets_the_default_bound
test_max_wall_ms_is_a_result_not_advice
fi
if [ "${FM_TEST_SUITE_PART:-0}" = 10 ]; then
FM_LOAD_ROOT_TASK=outer-suite test_job_remote_admission
test_jobs_parallel_scheduler_and_failure_propagation
test_known_red_failure_is_marked
test_job_wait_backs_off_its_poll
test_slot_waiter_starts_no_process_per_poll
test_slot_waiter_avoids_scanning_when_full
test_aggregate_json
test_remote_and_local_share_host_slot
test_remote_test_host
test_remote_copy_keeps_history
fi
