#!/usr/bin/env bash
# Behavioral coverage for bin/fm-capacity.sh: lane counting from task metadata,
# the factory policy, optional local cap and keyed limits, host-constraint
# verdicts from faked probes, beat pressure files (fresh, late, stale, missing,
# malformed, foreign, several), the --json document, --publish (atomic,
# throttled, boots, invalid config), --admit exit codes, captain presence and
# quota runway from fakes, graceful degradation, and a real-host smoke.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-capacity)
CAPACITY="$ROOT/bin/fm-capacity.sh"
export FM_TEST_LOCK_DIR="$TMP_ROOT/test-locks"
mkdir -p "$FM_TEST_LOCK_DIR"

# make_home <name> <ship-count> <secondmate-count>: a home with that many
# ship metas and secondmate metas.
make_home() {
  local home="$TMP_ROOT/$1" i
  mkdir -p "$home/state" "$home/config"
  i=0
  while [ "$i" -lt "$2" ]; do
    fm_write_meta "$home/state/ship-$i.meta" "kind=ship" "mode=no-mistakes"
    i=$((i + 1))
  done
  i=0
  while [ "$i" -lt "$3" ]; do
    fm_write_secondmate_meta "$home/state/sm-$i.meta" "$home"
    i=$((i + 1))
  done
  printf '%s\n' "$home"
}

# make_probes <dir> <load1> <mem-free-pct> <cores> <avail-kb>: fake Darwin
# probes. An empty value makes that probe fail.
make_probes() {
  local fakebin
  fakebin=$(fm_fakebin "$1")
  printf '#!/usr/bin/env bash\necho Darwin\n' > "$fakebin/uname"
  cat > "$fakebin/sysctl" <<SH
#!/usr/bin/env bash
case "\$2" in
  vm.loadavg) [ -n "$2" ] && echo "{ $2 ${6:-1.00} 1.00 }" ;;
  kern.memorystatus_level) [ -n "$3" ] && echo "$3" ;;
  hw.logicalcpu) [ -n "$4" ] && echo "$4" ;;
  hw.memsize) [ -f "$fakebin/memsize" ] && cat "$fakebin/memsize" ;;
  kern.boottime) [ -f "$fakebin/boottime" ] && echo "{ sec = \$(cat "$fakebin/boottime"), usec = 0 } Thu Oct  8 21:11:00 2026" ;;
esac
SH
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fakebin/getconf"
  cat > "$fakebin/df" <<SH
#!/usr/bin/env bash
[ -n "$5" ] || exit 1
echo "Filesystem 1024-blocks Used Available Capacity Mounted"
echo "/dev/fake 999999999 1 $5 1% /"
SH
  chmod +x "$fakebin"/*
  printf '%s\n' "$fakebin"
}

run_capacity() {  # <home> <fakebin>
  PATH="$2:$BASE_PATH" FM_HOME="$1" "$CAPACITY" 2>&1
}

test_configured_load_admission() {
  local home fakebin rc brief
  home=$(make_home configured-load 4 0)
  brief="$home/heavy.md"
  printf 'Dispatch CPU: heavy\n' > "$brief"
  fakebin=$(make_probes "$TMP_ROOT/p-configured-load" 7.00 65 4 20971520 7.00)
  printf '12\nmax-load1 40\nmax-load5-per-core 4\nmin-avail-gb 1\n' > "$home/config/lane-capacity"
  rc=0
  PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --admit >/dev/null 2>&1 || rc=$?
  expect_code 0 "$rc" "configured load and available lanes must admit above core count"
  printf '12\nmax-load1 6\nmax-load5-per-core 4\nmin-avail-gb 1\n' > "$home/config/lane-capacity"
  printf '1\nFleet pause\n' > "$home/state/.pause-general"
  local constrained
  constrained=$(run_capacity "$home" "$fakebin") || fail 'combined capacity report failed'
  assert_contains "$constrained" 'free_lanes=0 reason=load,pause' 'a new launch stays deferred'
  assert_contains "$constrained" 'review_existing=true' 'the existing worker stays visible to the primary'
  rm -f -- "$home/state/.pause-general"
  printf '12\nmax-load5-per-core 4\nmin-avail-gb 1\n' > "$home/config/lane-capacity"
  rc=0
  PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --admit >/dev/null 2>&1 || rc=$?
  expect_code 0 "$rc" "a configured sustained threshold replaces the generic CPU probe"
  fakebin=$(make_probes "$TMP_ROOT/p-saturated-load" 5.40 65 4 20971520 16.00)
  rc=0
  PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --admit >/dev/null 2>&1 || rc=$?
  expect_code 0 "$rc" "sustained load must leave eligible model work admissible"
  rc=0
  PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --admit --task-brief "$brief" >/dev/null 2>&1 || rc=$?
  expect_code 75 "$rc" "configured sustained load per core must defer heavy work at its threshold"
  fakebin=$(make_probes "$TMP_ROOT/p-configured-load" 7.00 65 4 20971520 7.00)
  rc=0
  PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --admit-notice --task-brief "$brief" >/dev/null 2>&1 || rc=$?
  expect_code 0 "$rc" "heavy work must become eligible when sustained load falls"
  printf '4\nmax-load1 16\n' > "$home/config/lane-capacity"
  rc=0
  PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --admit >/dev/null 2>&1 || rc=$?
  expect_code 75 "$rc" "a full configured lane limit must defer"
  printf '34359738368\n' > "$fakebin/memsize"
  printf '12\nmax-load1 16\nmin-avail-gb 21\n' > "$home/config/lane-capacity"
  rc=0
  PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --admit >/dev/null 2>&1 || rc=$?
  expect_code 75 "$rc" "insufficient configured memory must defer"
  pass "configured load permits admission while lane and memory limits remain enforced"
}

test_test_queue_admission() {
  local home fakebin
  home=$(make_home test-queue 1 0)
  fakebin=$(make_probes "$TMP_ROOT/p-test-queue" 7.00 65 4 20971520)
  printf '12\nmax-load1 40\n' > "$home/config/lane-capacity"
  PATH="$fakebin:$PATH" FM_HOME="$home" python3 - "$CAPACITY" <<'PY' ||
import fcntl, json, os, pathlib, subprocess, sys, time

prefix = pathlib.Path(os.environ["FM_TEST_LOCK_DIR"]) / f"firstmate-test-{os.getuid()}-"
def hold(name, record):
    stream = open(f"{prefix}{name}", "w")
    fcntl.flock(stream, fcntl.LOCK_EX)
    stream.write(record)
    stream.flush()
    return stream

def capacity(flag):
    return subprocess.run(["bash", sys.argv[1], flag], capture_output=True, text=True)

def admit_work(flag):
    home = pathlib.Path(os.environ["FM_HOME"])
    for role in ("scout", "ship"):
        brief = home / "data" / role / "brief.md"
        brief.parent.mkdir(parents=True, exist_ok=True)
        brief.write_text(f"# {role}\nDispatch CPU: light\n")
        result = subprocess.run(["bash", sys.argv[1], flag, "--task-brief", str(brief)],
                                capture_output=True, text=True)
        assert result.returncode == 0, (role, result)

with hold("1.lock", "101"), hold("2.lock", "104 6e6577"), hold("run-active", f"101 2 {time.time()} 0"):
    assert capacity("--admit").returncode == 0, "full slots with no queue"
    with hold("run-waiting", f"102 2 {time.time()} 0 0 6e6577"):
        for flag in ("--admit", "--admit-notice"):
            admit_work(flag)
        verdict = json.loads(capacity("--json").stdout)
        assert verdict["test_slots"] == dict(slots=2, occupied=2, waiting_runs=1), verdict
        assert verdict["verdict"]["free_lanes"] > 0, verdict
    assert capacity("--admit").returncode == 0, "released wait record"
    with hold("run-nested-held", f"103 2 {time.time()} 0 1"):
        assert capacity("--admit").returncode == 0, "borrowed slot already executing"
        with hold("run-nested-waiting", f"103 2 {time.time()} 0 0"):
            assert capacity("--admit").returncode == 0, "nested wait blocked worker admission"

marker = pathlib.Path(os.environ["FM_HOME"]) / "state" / ".last-lane-launch"
marker.touch()
def started(minutes_ago):
    stamp = time.time() - 60 * minutes_ago
    os.utime(marker, (stamp, stamp))

with hold("1.lock", "101"), hold("run-active", f"101 4 {time.time()} 0 1"):
    started(0)
    for flag in ("--admit", "--admit-notice"):
        verdict = capacity(flag)
        assert verdict.returncode == 75 and "observing load" in verdict.stderr, verdict
    started(2)
    assert capacity("--admit").returncode == 0, "one-minute load window passed with tests running"
    verdict = json.loads(capacity("--json").stdout)
    assert verdict["test_slots"] == dict(slots=4, occupied=1, waiting_runs=0), verdict
    assert verdict["verdict"]["free_lanes"] > 0, verdict
PY
    fail "test demand must be observable without controlling worker admission"
  pass "a full test queue stays visible and leaves work admission subject to its own limits"
}

test_governor_replaces_hand_set_thresholds() {
  local home fakebin fixture pool rc out doc
  home=$(make_home governor 0 0)
  fakebin=$(make_probes "$TMP_ROOT/p-governor" 7.00 65 4 20971520 7.00)
  printf '12\nmax-load1 6\nmax-load5-per-core 1\nmin-avail-gb 21\n' > "$home/config/lane-capacity"
  fixture="$TMP_ROOT/governor-fixture.json" pool="$TMP_ROOT/governor-pool"
  printf '{"hardware":{"cores":8,"memory":17179869184,"swap":0},"sample":{"outside":0.5,"runnable":2,"available":12884901888,"swapin":0,"psi_some":null,"psi_full":null,"pressure_level":1}}\n' > "$fixture"
  governed() {
    PATH="$fakebin:$BASE_PATH" FM_HOME="$home" FM_USAGE_PROFILE=dedicated FM_GOVERNOR_DIR="$pool" \
      FM_GOVERNOR_FIXTURE="$fixture" FM_GOVERNOR_TIME_SCALE=0.1 "$@"
  }
  rc=0
  out=$(governed "$CAPACITY" --admit 2>&1) || rc=$?
  expect_code 0 "$rc" "the governor's verdict must replace max-load1 and min-avail-gb: $out"
  doc=$(governed "$CAPACITY" --json 2>/dev/null)
  if [ "$(jq -r '.governor.profile' <<< "$doc")" != dedicated ] ||
    ! jq -e '.governor.superseded_limits | index("max_load1")' <<< "$doc" >/dev/null; then
    fail "the capacity document must name the profile and the superseded limits: $doc"
  fi
  rc=0
  out=$(governed "$CAPACITY" --check-load-wait 10 2>/dev/null) || rc=$?
  expect_code 0 "$rc" "a load wait below the governor's contention line (8 cores x 2) is refused"
  [ "$out" = 16 ] || fail "the refused load wait must name the governor's line, not max-load5-per-core: $out"
  rc=0
  governed "$CAPACITY" --check-load-wait 20 >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "a load wait above the governor's contention line is accepted"
  rc=0
  FM_GOVERNOR_OWNER=ship-new governed "$CAPACITY" --admit >/dev/null 2>&1 || rc=$?
  expect_code 0 "$rc" "an owned launch is admitted"
  governed python3 -B "$ROOT/bin/fm-governor.py" status --json | jq -e '.units[] | select(.owner == "ship-new")' >/dev/null ||
    fail "an owned admitted launch must hold its place in the governor's pool"
  # A session mostly waits on its model: critical CPU contention beside the
  # held launch still admits the next one while memory has room.
  printf '{"hardware":{"cores":8,"memory":17179869184,"swap":0},"sample":{"outside":0.5,"runnable":40,"available":12884901888,"swapin":0,"psi_some":null,"psi_full":null,"pressure_level":1}}\n' > "$fixture"
  sleep 1
  rc=0
  out=$(governed "$CAPACITY" --admit 2>&1) || rc=$?
  expect_code 0 "$rc" "critical CPU contention must not defer a launch while memory has room: $out"
  printf '{"hardware":{"cores":8,"memory":17179869184,"swap":0},"sample":{"outside":0.5,"runnable":40,"available":268435456,"swapin":0,"psi_some":null,"psi_full":null,"pressure_level":1}}\n' > "$fixture"
  sleep 1
  rc=0
  out=$(governed "$CAPACITY" --admit 2>&1) || rc=$?
  [ "$rc" -eq 75 ] && [[ "$out" == *"machine: critical memory contention"* ]] ||
    fail "critical memory contention must defer a launch through the governor: rc=$rc $out"
  printf '12\nmax-load1 6\n' > "$home/config/lane-capacity"
  rc=0
  PATH="$fakebin:$BASE_PATH" FM_HOME="$home" FM_USAGE_PROFILE=off "$CAPACITY" --admit >/dev/null 2>&1 || rc=$?
  expect_code 75 "$rc" "profile off keeps the hand-set thresholds (the way back)"
  pass "a usage profile hands load and memory admission to the governor; off restores the thresholds"
}

test_parked_worker_releases_lane() {
  local home fakebin out
  home=$(make_home parked-lane 1 0)
  fakebin=$(make_probes "$TMP_ROOT/p-parked-lane" 0.50 60 8 20971520)
  printf '#!/usr/bin/env bash\necho "no server running on test" >&2\nexit 1\n' > "$fakebin/tmux"
  chmod +x "$fakebin/tmux"
  fm_write_meta "$home/state/ship-0.meta" "kind=ship" "window=test:fm-ship-0" "worktree=$home" "project=$home" "spawn_gen=one"
  printf 'spawn_gen=one\npark_phase=parked\n' > "$home/state/ship-0.parked"
  printf '1\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$out" 'free_lanes=1 reason=ok lanes=0' "a fully parked worker must free its lane"
  mkdir "$home/state/.control-ship-0.lock"
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$out" 'free_lanes=0 reason=full lanes=1' "a worker resuming must retain its lane"
  rmdir "$home/state/.control-ship-0.lock"
  printf 'spawn_gen=one\npark_phase=stopping\n' > "$home/state/ship-0.parked"
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$out" 'free_lanes=0 reason=full lanes=1' "an incomplete park must retain its lane"
  printf 'spawn_gen=other\npark_phase=parked\n' > "$home/state/ship-0.parked"
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$out" 'free_lanes=0 reason=full lanes=1' "an old parking record must not free a new worker's lane"
  fm_write_meta "$home/state/ship-0.meta" "kind=ship" "window=test:fm-ship-0" "worktree=" "project=$home" \
    "spawn_gen=one" "archive_gen=one" "archive_source=$home" "archive_ref=refs/firstmate/archive/ship-0"
  fm_write_meta "$home/state/ship-0.parked" "window=test:fm-ship-0" "worktree=$home" "spawn_gen=one" "park_phase=parked"
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$out" 'free_lanes=1 reason=ok lanes=0' "an archived park retains just the source, and must release its lane"
  pass "only the current fully parked worker releases its lane"
}

test_no_target_does_not_limit_running_lanes() {
  local home fakebin out rc
  home=$(make_home no-target 40 1)
  fakebin=$(make_probes "$TMP_ROOT/p-no-target" 0.50 60 8 20971520)
  printf '34359738368\n' > "$fakebin/memsize"
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  expect_code 0 "$rc" "absent target"
  assert_contains "$(printf '%s\n' "$out" | head -1)" \
    'capacity: free_lanes=32 reason=ok lanes=40 target=none secondmates=1 load1=0.50 cores=8 mem_free_pct=60 disk_free_mb=20480' \
    "an uncapped home must report the new lanes that fit in memory"
  pass "running lanes do not impose an artificial ceiling on an uncapped home"
}

test_no_target_applies_host_constraints() {
  local home fakebin out rc
  home=$(make_home no-target-constrained 1 0)
  fakebin=$(make_probes "$TMP_ROOT/p-no-target-constrained" 70.00 9 8 1048576)
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  expect_code 0 "$rc" "absent target on a constrained host"
  assert_contains "$out" 'free_lanes=0 reason=cpu,memory,disk ' "an uncapped home still enforces the host safeguards"
  assert_contains "$out" 'Constrained: cpu,memory,disk' "the report shows why admission is held"
  pass "an uncapped home still applies CPU, memory and disk safeguards"
}

test_factory_load_per_core() {
  local home fakebin os cores load expected rc
  home=$(make_home factory-load 2 0)
  while IFS='|' read -r os cores load expected; do
    fakebin=$(make_probes "$TMP_ROOT/p-factory-load" "$load" 65 "$cores" 20971520)
    if [ "$os" = Linux ]; then
      printf '#!/usr/bin/env bash\necho Linux\n' > "$fakebin/uname"
      printf '#!/usr/bin/env bash\necho %s\n' "$cores" > "$fakebin/getconf"
      cat > "$fakebin/cat" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = /proc/loadavg ]; then
  echo "$load 1.00 1.00 1/200 1"
else
  exec /bin/cat "\$@"
fi
SH
      cat > "$fakebin/awk" <<'SH'
#!/usr/bin/env bash
if [ "${!#}" = /proc/meminfo ]; then
  echo '75 24.00 32.00'
else
  exec /usr/bin/awk "$@"
fi
SH
      chmod +x "$fakebin/cat" "$fakebin/awk"
    fi
    rc=0
    PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --admit >/dev/null 2>&1 || rc=$?
    expect_code "$expected" "$rc" "$os with $cores cores at load $load"
  done <<'ROWS'
Darwin|4|31.99|0
Darwin|4|32.00|75
Linux|1|8.00|75
Linux|16|127.99|0
Linux|16|128.00|75
ROWS
  fakebin=$(make_probes "$TMP_ROOT/p-factory-notice" 31.99 65 4 20971520)
  rc=0
  PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --admit-notice >/dev/null 2>&1 || rc=$?
  expect_code 75 "$rc" "notice must apply its margin to the scaled threshold"
  assert_equals 32 "$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --check-load-wait 25)" \
    "a load wait must receive the scaled threshold"
  fakebin=$(make_probes "$TMP_ROOT/p-factory-missing" 100 "" "" "")
  capacity_doc "$home" "$fakebin" | jq -e '
    .cap.target == null and .limits.max_load1_per_core == 8 and
    .verdict.admit and .verdict.free_lanes == null' >/dev/null ||
    fail "unknown measurements should keep the count unknown and allow admission"
  fakebin=$(make_probes "$TMP_ROOT/p-factory-no-load" "" "" 4 "")
  PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --admit ||
    fail "unavailable load with a known core count must allow admission"
  pass "Darwin and Linux admission enforce eight times the online CPU count and tolerate unreadable probes"
}

test_local_policy_override() {
  local home fakebin out rc=0
  home=$(make_home local-policy 1 0)
  fakebin=$(make_probes "$TMP_ROOT/p-local-policy" 32.00 65 4 20971520)
  : > "$home/config/lane-capacity-policy"
  PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --admit ||
    fail "an empty local policy must override the bundle"
  printf 'max-load1-per-core 7\n' > "$home/config/lane-capacity-policy"
  PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --admit >/dev/null 2>&1 || rc=$?
  expect_code 75 "$rc" "a deliberate local policy overrides the factory threshold"
  printf '2\nmax-load1 40\n' > "$home/config/lane-capacity"
  PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --admit ||
    fail "an existing raw load threshold must still take precedence"
  chmod 000 "$home/config/lane-capacity-policy"
  rc=0
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --admit 2>&1) || rc=$?
  expect_code 1 "$rc" "unreadable local policy must be reported"
  assert_contains "$out" 'config/lane-capacity-policy: unreadable' 'policy diagnostic must identify the setting'
  pass "local cap, legacy thresholds and local policy keep their precedence"
}

test_target_yields_open_lanes_and_full() {
  local home fakebin out
  home=$(make_home target 2 1)
  fakebin=$(make_probes "$TMP_ROOT/p-target" 0.50 60 8 20971520)
  printf '5\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$out" 'capacity: free_lanes=3 reason=ok lanes=2 target=5 secondmates=1 ' \
    "secondmates must not consume lanes"
  printf '2\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$out" 'free_lanes=0 reason=full lanes=2 target=2' "target reached must be full"
  printf '1\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$out" 'free_lanes=0 reason=full lanes=2 target=1' "over target must not go negative"
  pass "a target yields open lanes, full, and never a negative count"
}

test_host_constraints_close_lanes() {
  local home fakebin out
  home=$(make_home constrained 1 0)
  printf '6\n' > "$home/config/lane-capacity"
  fakebin=$(make_probes "$TMP_ROOT/p-busy" 8.00 60 8 20971520)
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$out" 'free_lanes=5 reason=ok ' "load at core count must not hold agent lanes"
  fakebin=$(make_probes "$TMP_ROOT/p-cpu" 64.00 60 8 20971520)
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$out" 'free_lanes=0 reason=cpu ' "a saturated host must constrain"
  fakebin=$(make_probes "$TMP_ROOT/p-all" 70.00 9 8 1048576)
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$out" 'free_lanes=0 reason=cpu,memory,disk ' "every constraint must be named"
  assert_contains "$out" 'Constrained: cpu,memory,disk' "human summary must name constraints"
  fakebin=$(make_probes "$TMP_ROOT/p-edge" 63.99 10 8 5242880)
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$out" 'free_lanes=5 reason=ok ' "values just inside thresholds must not constrain"
  printf '6\nmax-load1 12\n' > "$home/config/lane-capacity"
  fakebin=$(make_probes "$TMP_ROOT/p-cfgload" 8.00 60 8 20971520)
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$out" 'free_lanes=5 reason=ok ' "a configured max-load1 replaces the load-at-core-count probe"
  printf '6\n' > "$home/config/lane-capacity"
  pass "cpu, memory, and disk pressure close every lane and are named"
}

test_unavailable_probes_degrade() {
  local home fakebin out rc
  home=$(make_home degrade 1 0)
  printf '4\n' > "$home/config/lane-capacity"
  fakebin=$(make_probes "$TMP_ROOT/p-none" "" "" "" "")
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  expect_code 0 "$rc" "unavailable probes"
  assert_contains "$out" 'capacity: free_lanes=3 reason=ok lanes=1 target=4 secondmates=0 load1=unknown cores=unknown mem_free_pct=unknown disk_free_mb=unknown' \
    "unavailable probes must print unknown and not constrain"
  pass "unavailable probes print unknown and do not constrain"
}

test_invalid_target_is_reported() {
  local home fakebin out rc
  home=$(make_home invalid 1 0)
  fakebin=$(make_probes "$TMP_ROOT/p-invalid" 0.50 60 8 20971520)
  printf 'lots\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  expect_code 1 "$rc" "invalid target"
  assert_contains "$out" 'free_lanes=unknown reason=invalid-target lanes=1 target=invalid' \
    "invalid target must not be guessed"
  assert_contains "$out" 'fm-capacity: config/lane-capacity: line 1: the first line must be the lane cap, one non-negative integer' \
    "invalid target must name the problem"
  local bad
  for bad in '3\n4\n' '1 2\n' '99999999999999999999\n'; do
    printf '%b' "$bad" >"$home/config/lane-capacity"
    out=$(run_capacity "$home" "$fakebin"); rc=$?
    expect_code 1 "$rc" "invalid target $bad"
    assert_contains "$out" 'reason=invalid-target' "target '$bad' must be rejected"
  done
  printf '  3 \n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  assert_contains "$out" 'target=3' "surrounding whitespace is tolerated"
  pass "a malformed target is reported, not guessed"
}

test_real_host_smoke() {
  local home out rc
  home=$(make_home real 0 0)
  out=$(FM_HOME="$home" "$CAPACITY" 2>&1); rc=$?
  expect_code 0 "$rc" "real host"
  case "$(printf '%s\n' "$out" | head -1)" in
    'capacity: free_lanes='*' reason='*' lanes=0 target=none secondmates=0 load1='*' cores='*' mem_free_pct='*' disk_free_mb='*) : ;;
    *) fail "real host line malformed: $out" ;;
  esac
  pass "real host probes produce a well-formed report"
}

# write_beat <file> <level> <avail-gb> <total-gb> <runq> <l1> <on-battery> [why]
# [disk-free-gb]: a lookout.beat 1.0 document with one disk row.
write_beat() {
  local why=${8:-} disk=${9:-500}
  local why_json='[]'
  [ -z "$why" ] || why_json="[\"$why\"]"
  cat > "$1" <<JSON
{"schema":"lookout.beat","schema_version":"1.0","host":"beat-host","os":"wsl","interval_s":15,
 "machine":{"id":"beat-host","status":"$2","load":{"l1":$6,"runq_per_core":$5},
  "mem":{"avail_gb":$3,"total_gb":$4,"swap_rate_pps_1m":0.5,"psi_some10":1.25},
  "disks":[{"label":"disk","free_gb":$disk}],"uptime_s":5000,"on_battery":$7,
  "pressure":{"level":"$2","why":$why_json},"beat":{"errors":[]}}}
JSON
}

# run_capacity_jq <home> <fakebin> [args]: like run_capacity, with jq reachable.
run_capacity_jq() {
  local home=$1 fakebin=$2
  shift 2
  PATH="$fakebin:$PATH" FM_HOME="$home" "$CAPACITY" "$@" 2>&1
}

# capacity_doc <home> <fakebin>: the --json document alone, stderr dropped.
capacity_doc() {
  PATH="$2:$PATH" FM_HOME="$1" "$CAPACITY" --json 2>/dev/null
}

test_config_keys_parse_and_refuse_guessing() {
  local home fakebin out rc
  home=$(make_home keys 1 0)
  fakebin=$(make_probes "$TMP_ROOT/p-keys" 0.50 60 8 20971520)
  cat > "$home/config/lane-capacity" <<CFG
# lanes this home runs at once
4   # the cap
min-avail-gb 2.5
min-disk-gb 3
pressure-file $home/beat-a.json
pressure-file $home/beat-b.json
reserve-flag $home/reserved.flag host reserved by the captain
captain-idle 300
max-load1 20
CFG
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  expect_code 0 "$rc" "valid keyed config"
  assert_contains "$out" 'capacity: free_lanes=3 reason=ok lanes=1 target=4 ' "keyed config must keep the cap on its first line"
  printf '4\nmin-avail-gb 2\nenforce\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  expect_code 1 "$rc" "unknown key"
  assert_contains "$out" "fm-capacity: config/lane-capacity: line 3: unknown key 'enforce'" "unknown key must be named with its line"
  assert_contains "$out" 'free_lanes=unknown reason=invalid-target lanes=1 target=invalid' "unknown key must invalidate the cap"
  printf '4\nmax-load1 20\nmax-load1 30\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  expect_code 1 "$rc" "repeated key"
  assert_contains "$out" 'line 3: max-load1 appears more than once' "a repeated single key must be refused"
  printf '4\nmin-disk-gb lots\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  expect_code 1 "$rc" "malformed value"
  assert_contains "$out" 'line 2: min-disk-gb needs a non-negative number' "a malformed value must be refused"
  printf 'min-avail-gb 2\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  expect_code 1 "$rc" "missing cap"
  assert_contains "$out" 'line 1: the first line must be the lane cap' "a file without the cap first must be refused"
  printf '4\npressure-file relative/beat.json\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin"); rc=$?
  expect_code 1 "$rc" "relative pressure file"
  assert_contains "$out" 'line 2: pressure-file takes one absolute path' "a relative pressure file must be refused"
  pass "keyed config lines parse, and unknown, repeated, or malformed lines are refused"
}

test_fresh_beat_replaces_probes() {
  local home fakebin out doc
  home=$(make_home beat 1 0)
  # Probes say constrained on load; a fresh ok beat replaces them.
  fakebin=$(make_probes "$TMP_ROOT/p-beat" 9.00 60 8 20971520)
  write_beat "$home/beat.json" ok 13.5 25.2 0.29 24.7 false
  printf '4\npressure-file %s\n' "$home/beat.json" > "$home/config/lane-capacity"
  out=$(run_capacity_jq "$home" "$fakebin")
  assert_contains "$out" 'capacity: free_lanes=3 reason=ok lanes=1 target=4 secondmates=0 load1=9.00 cores=8 ' \
    "a fresh ok beat must replace the raw load probe"
  assert_contains "$out" 'Pressure: ok from beat.' "the summary must name the beat basis"
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals 'beat|ok|13.5|25.2|0.29|0.5|1.25|24.7|false|disk:500|beat-host' \
    "$(printf '%s\n' "$doc" | jq -r '.pressure | [.basis,.level,.avail_gb,.total_gb,.runq_per_core,.swap_rate_pps_1m,.mem_stall_pct,.load1,.on_battery,(.disks[0] | "\(.label):\(.free_gb)")] | join("|")')|$(printf '%s\n' "$doc" | jq -r .machine)" \
    "the document must carry the beat's own numbers and host"
  write_beat "$home/beat.json" warn 13.5 25.2 0.29 2.0 false "swapping 410 pages/s"
  out=$(run_capacity_jq "$home" "$fakebin")
  assert_contains "$out" 'free_lanes=0 reason=pressure ' "a warn beat must close lanes"
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals 'false|pressure warn|pressure_why=1' \
    "$(printf '%s\n' "$doc" | jq -r '"\(.verdict.admit)|\(.verdict.reasons | join(","))|\(.pressure.why | join(","))"')" \
    "the verdict must refuse with the beat's level and only count its reasons"
  out=$(PATH="$fakebin:$PATH" FM_HOME="$home" "$CAPACITY" --json 2>&1 >/dev/null)
  assert_contains "$out" 'fm-capacity: reason: pressure warn: swapping 410 pages/s' "the beat's own reason must stay on stderr"
  pass "a fresh beat replaces probes, and its warn level closes lanes with its reason"
}

test_late_stale_missing_and_malformed_beats() {
  local home fakebin out doc now
  home=$(make_home stale 1 0)
  fakebin=$(make_probes "$TMP_ROOT/p-stale" 0.50 60 8 20971520)
  now=$(date +%s)
  printf '4\npressure-file %s\n' "$home/beat.json" > "$home/config/lane-capacity"
  write_beat "$home/beat.json" ok 13.5 25.2 0.29 2.0 false
  fm_touch_epoch "$((now - 45))" "$home/beat.json"
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals 'beat|true' "$(printf '%s\n' "$doc" | jq -r '"\(.pressure.basis)|\(.pressure.why | any(test("^beat-host: beat 4[5-9] s old$")))"')" \
    "a late beat must still count, with its age in why"
  fm_touch_epoch "$((now - 600))" "$home/beat.json"
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals 'probe|ok|true' "$(printf '%s\n' "$doc" | jq -r '"\(.pressure.basis)|\(.pressure.level)|\(.pressure.why | any(test("^beat-host: beat 60[0-9] s old$")))"')" \
    "a stale beat must fall back to probes with its age in why"
  out=$(run_capacity_jq "$home" "$fakebin")
  assert_contains "$out" 'capacity: free_lanes=3 reason=ok ' "a stale beat must not close lanes"
  rm -f "$home/beat.json"
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals 'probe|pressure-file 1: beat absent' "$(printf '%s\n' "$doc" | jq -r '"\(.pressure.basis)|\(.pressure.why | join(","))"')" \
    "a missing beat must fall back to probes"
  printf '{not json' > "$home/beat.json"
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals 'probe|pressure-file 1: beat unreadable' "$(printf '%s\n' "$doc" | jq -r '"\(.pressure.basis)|\(.pressure.why | join(","))"')" \
    "a malformed beat must fall back to probes"
  printf '{"schema":"lookout.beat","schema_version":"2.0","machine":{}}' > "$home/beat.json"
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals 'probe|pressure-file 1: not a lookout.beat 1.x document' "$(printf '%s\n' "$doc" | jq -r '"\(.pressure.basis)|\(.pressure.why | join(","))"')" \
    "a foreign document must fall back to probes"
  fakebin=$(make_probes "$TMP_ROOT/p-stale-none" "" "" "" "")
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals 'none|unknown|true' "$(printf '%s\n' "$doc" | jq -r '"\(.pressure.basis)|\(.pressure.level)|\(.verdict.admit)"')" \
    "no beat and no probe must leave pressure unknown without refusing"
  pass "late beats count, and stale, missing, malformed, or foreign beats fall back to probes"
}

test_several_pressure_files() {
  local home fakebin doc
  home=$(make_home several 0 0)
  fakebin=$(make_probes "$TMP_ROOT/p-several" 0.50 60 8 20971520)
  write_beat "$home/vm.json" ok 13.5 25.2 0.29 2.0 false "" 700
  write_beat "$home/win.json" critical 2.0 64 1.5 9.0 false "memory 6% available" 40
  printf '4\nmin-disk-gb 60\npressure-file %s\npressure-file %s\n' "$home/vm.json" "$home/win.json" > "$home/config/lane-capacity"
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals 'critical|13.5|2|beat-host: pressure_why=1' \
    "$(printf '%s\n' "$doc" | jq -r '.pressure | "\(.level)|\(.avail_gb)|\(.disks | length)|\(.why | join(","))"')" \
    "the worst fresh level must win while the first fresh file supplies memory"
  assert_equals 'disk: beat-host disk 40 GB free, under 60 GB,pressure critical' \
    "$(printf '%s\n' "$doc" | jq -r '.verdict.reasons | join(",")')" "every fresh disk row must count against min-disk-gb"
  pass "several pressure files: worst level wins, first supplies memory, every disk counts"
}

test_beat_with_missing_fields() {
  local home fakebin out doc
  home=$(make_home sparse 1 0)
  fakebin=$(make_probes "$TMP_ROOT/p-sparse" 24.00 60 32 20971520)
  cat > "$home/beat.json" <<'JSON'
{"schema":"lookout.beat","schema_version":"1.0","host":"mac-host",
 "machine":{"load":{"runq_per_core":0.2},"mem":{"total_gb":16,"swap_rate_pps_1m":0},
  "on_battery":false,"pressure":{"level":"ok","why":[]},
  "beat":{"errors":["sensor /dev/x unreadable","psi absent"]}}}
JSON
  printf '4
min-avail-gb 2
min-disk-gb 60
max-load1 20
pressure-file %s
' "$home/beat.json" > "$home/config/lane-capacity"
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals 'beat|ok|null|16|null|null|false|beat_errors=2|mac-host' \
    "$(printf '%s\n' "$doc" | jq -r '.pressure | [.basis,.level,.avail_gb,.total_gb,.mem_stall_pct,.load1,.on_battery,(.why | join(","))] | map(tostring) | join("|")')|$(printf '%s\n' "$doc" | jq -r .machine)" \
    "missing beat fields must stay empty, not shift later fields"
  assert_equals 'disk: home 20.0 GB free, under 60 GB,load: 24.00 over its max-load1 20' \
    "$(printf '%s\n' "$doc" | jq -r '.verdict.reasons | join(",")')" \
    "limits must fall back to probes where the beat is silent"
  printf '%s\n' "$doc" > "$TMP_ROOT/sparse-doc.json"
  assert_no_grep /dev/x "$TMP_ROOT/sparse-doc.json" "beat error text must never be published"
  out=$(run_capacity_jq "$home" "$fakebin")
  assert_contains "$out" 'capacity: free_lanes=0 reason=disk,load ' "probe fallbacks must close lanes"
  pass "a beat with missing fields keeps its fields aligned and limits fall back to probes"
}

test_memory_counts_the_lanes_that_fit() {
  local home fakebin out gb level cfg expected
  home=$(make_home fit 6 0)
  # Synthetic macOS hosts: hw.memsize bytes and kern.memorystatus_level percent.
  while IFS='|' read -r gb level cfg expected; do
    fakebin=$(make_probes "$TMP_ROOT/p-fit-$gb-$level" 0.50 "$level" 8 20971520)
    printf '%s\n' "$((gb * 1073741824))" > "$fakebin/memsize"
    printf '16\n%b' "$cfg" > "$home/config/lane-capacity"
    out=$(run_capacity "$home" "$fakebin")
    assert_contains "$out" "capacity: free_lanes=$expected " "$gb GB at $level% ($cfg) must open the lanes that fit in memory: $out"
  done <<'ROWS'
8|11||0 reason=memory
8|20||1 reason=ok
8|30||2 reason=ok
16|20||3 reason=ok
16|50||10 reason=ok
32|10||0 reason=memory
32|30||10 reason=ok
32|30|lane-footprint-gb 2\n|3 reason=ok
8|30|min-avail-gb 1\nlane-footprint-gb 0.45\n|3 reason=ok
8|30|min-avail-gb 2\n|0 reason=memory
ROWS
  fakebin=$(make_probes "$TMP_ROOT/p-fit-8-30" 0.50 30 8 20971520)
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" "$CAPACITY" --admit 2>&1)
  assert_contains "$out" 'memory: no room for a 0.5 GB lane (default): 2.40 GB available, 2 GB kept' "the memory cause must give the real figures: $out"
  printf '16\nlane-footprint-gb 0\n' > "$home/config/lane-capacity"
  out=$(run_capacity "$home" "$fakebin")
  assert_contains "$out" 'line 2: lane-footprint-gb needs a positive number' "a zero lane footprint must be refused"
  pass "memory opens only the lanes that fit above the kept reserve, on synthetic macOS hosts"
}

test_lane_footprint_is_measured_from_live_lanes() {
  local home fakebin doc state small stale big i
  command -v python3 >/dev/null 2>&1 || { printf 'ok - skipped measured footprint (python3 absent)\n'; return; }
  home=$(make_home measured 0 0)
  state=$(cd "$home/state" && pwd -P)
  fakebin=$(make_probes "$TMP_ROOT/p-measured" 0.50 50 8 20971520)
  printf '%s\n' 8589934592 > "$fakebin/memsize"
  printf '16\n' > "$home/config/lane-capacity"
  fm_write_meta "$home/state/small.meta" "kind=ship" "process_scope=$state/small:g1"
  fm_write_meta "$home/state/big.meta" "kind=ship" "process_scope=$state/big:g1"
  fm_write_meta "$home/state/stale.meta" "kind=ship" "process_scope=$state/stale:g2"
  FM_WORKER_PROCESS_SCOPE="$state/small:g1" sleep 60 & small=$!
  FM_WORKER_PROCESS_SCOPE="$state/stale:g1" sleep 60 & stale=$!
  FM_WORKER_PROCESS_SCOPE="$state/big:g1" python3 -c 'import time; b = b"x" * (400 << 20); time.sleep(60)' & big=$!
  i=0
  until [ "$(ps -o rss= -p "$big" 2>/dev/null | tr -d ' ')" -gt 400000 ] 2>/dev/null || [ "$i" -ge 100 ]; do sleep 0.1; i=$((i + 1)); done
  doc=$(capacity_doc "$home" "$fakebin")
  kill "$small" "$stale" "$big" 2>/dev/null; wait "$small" "$stale" "$big" 2>/dev/null
  assert_equals 'measured|2' "$(printf '%s\n' "$doc" | jq -r '.memory | "\(.footprint_basis)|\(.measured_lanes)"')" \
    "only live lanes whose record still owns their scope may be measured"
  printf '%s\n' "$doc" | jq -e '.memory.lane_footprint_gb > 0.38 and .memory.lane_footprint_gb < 0.6' >/dev/null ||
    fail "the measured footprint must be the larger live lane's resident memory: $(printf '%s\n' "$doc" | jq -c .memory)"
  assert_equals '0.5|default|0' "$(capacity_doc "$home" "$fakebin" | jq -r '.memory | "\(.lane_footprint_gb)|\(.footprint_basis)|\(.measured_lanes)"')" \
    "without a measurable lane the footprint must fall back to half a gigabyte"
  pass "the lane footprint is measured from the resident memory of live lanes"
}

# Shared pages count once, and one heavy lane does not set every lane's cost.
test_lane_footprint_counts_shared_memory_once() {
  local home fakebin doc state pids=() i lane line
  command -v python3 >/dev/null 2>&1 || { printf 'ok - skipped shared footprint (python3 absent)\n'; return; }
  [ -r /proc/self/smaps_rollup ] || { printf 'ok - skipped shared footprint (no proportional memory on this platform)\n'; return; }
  home=$(make_home shared 0 0)
  state=$(cd "$home/state" && pwd -P)
  fakebin=$(make_probes "$TMP_ROOT/p-shared" 0.50 50 8 20971520)
  printf '%s\n' 8589934592 > "$fakebin/memsize"
  printf '16\n' > "$home/config/lane-capacity"
  for lane in s1 s2 s3 heavy; do
    fm_write_meta "$home/state/$lane.meta" "kind=ship" "process_scope=$state/$lane:g1"
  done
  for lane in s1 s2 s3; do
    FM_WORKER_PROCESS_SCOPE="$state/$lane:g1" sleep 60 & pids+=("$!")
  done
  FM_WORKER_PROCESS_SCOPE="$state/heavy:g1" python3 -c 'import os, time; b = b"x" * (400 << 20); os.fork(); time.sleep(60)' & pids+=("$!")
  i=0
  until [ "$(python3 "$ROOT/bin/fm-worker-processes.py" footprint "$state" | awk '$1 == "heavy" {print $2}')" -gt 300000 ] 2>/dev/null || [ "$i" -ge 100 ]; do sleep 0.1; i=$((i + 1)); done
  line=$(python3 "$ROOT/bin/fm-worker-processes.py" footprint "$state" | awk '$1 == "heavy" {print $2}')
  doc=$(capacity_doc "$home" "$fakebin")
  pkill -P "${pids[3]}" 2>/dev/null; kill "${pids[@]}" 2>/dev/null; wait "${pids[@]}" 2>/dev/null
  [ "${line:-0}" -gt 300000 ] && [ "$line" -lt 600000 ] ||
    fail "a parent and child sharing 400 MB must count it once, not twice: ${line:-none} KB"
  assert_equals 'measured|4|0.3' "$(printf '%s\n' "$doc" | jq -r '.memory | "\(.footprint_basis)|\(.measured_lanes)|\(.lane_footprint_gb)"')" \
    "one heavy lane among four must not set every new lane's footprint"
  pass "the lane footprint counts shared memory once and ignores a lone heavy lane"
}

test_herdr_lanes_read_one_pane_listing() {
  local home fakebin out doc id
  home=$(make_home herdr-listing 0 0)
  for id in live gone parked; do
    printf '%s\n' "kind=ship" "backend=herdr" "endpoint_task_id=$id" "herdr_session=default" \
      "herdr_workspace_id=w1" "herdr_tab_id=w1:t1" "herdr_pane_id=w1:p-$id" "window=default:w1:p-$id" \
      "worktree=$home/wt-$id" "project=$home" "spawn_gen=g-$id" > "$home/state/$id.meta"
  done
  printf '%s\n' "spawn_gen=g-parked" "park_phase=stopping" "park_phase=parked" > "$home/state/parked.parked"
  fakebin=$(make_probes "$TMP_ROOT/p-herdr-listing" 1.00 60 8 20971520)
  cat > "$fakebin/herdr" <<SH
#!/usr/bin/env bash
if [ "\$1 \$2" = "pane list" ]; then
  printf 'list\n' >> "$fakebin/listings"
  printf '%s\n' '{"result":{"panes":[{"pane_id":"w1:p-live","agent_status":"working"}]}}'
  exit 0
fi
if [ "\$1 \$2 \$3" = "pane get w1:p-parked" ]; then
  printf '%s\n' '{"error":{"code":"pane_not_found"}}'
  exit 1
fi
printf '%s\n' "\$*" >> "$fakebin/slow-path"
exit 1
SH
  chmod +x "$fakebin/herdr"
  out=$(run_capacity_jq "$home" "$fakebin" --json) || fail "capacity failed: $out"
  doc=$(jq -c . <<< "$out") || fail "capacity emitted diagnostics alongside its JSON: $out"
  assert_equals "$(jq -c '.lanes.ids' <<< "$doc")" '["gone","live"]' \
    "a working pane counts, an absent unparked pane counts, and an absent parked pane does not"
  [ ! -e "$fakebin/slow-path" ] || fail "listed lanes still took a per-pane Herdr read: $(cat "$fakebin/slow-path")"
  assert_equals list "$(cat "$fakebin/listings")" "all three records share one pane listing"
  # A pre-existing archived scout retains its old endpoint in the receipt,
  # while the current metadata has no worktree to validate on the fast path.
  fm_write_meta "$home/state/parked.meta" "kind=scout" "backend=herdr" "endpoint_task_id=parked" "herdr_session=default" \
    "herdr_workspace_id=w1" "herdr_tab_id=w1:t1" "herdr_pane_id=w1:p-parked" "window=default:w1:p-parked" \
    "worktree=" "project=$home" "spawn_gen=g-parked" "archive_gen=g-parked" "archive_source=$home/wt-parked" \
    "archive_ref=refs/firstmate/archive/parked" "archive_source_released=1"
  fm_write_meta "$home/state/parked.parked" "window=default:w1:p-parked" "worktree=$home/wt-parked" \
    "spawn_gen=g-parked" "park_phase=stopping" "park_phase=parked"
  printf 'blocked: awaiting a reviewer\n' > "$home/state/parked.status"
  out=$(run_capacity_jq "$home" "$fakebin" --json) || fail "archived capacity check failed: $out"
  assert_equals '["gone","live"]' "$(jq -c '.lanes.ids' <<< "$out")" \
    "a blocked, archived worker with a confirmed absent endpoint must still release its lane"
  pass "Herdr lanes are counted from one pane listing"
}

test_limits_and_admit() {
  local home fakebin out rc
  home=$(make_home limits 1 0)
  fakebin=$(make_probes "$TMP_ROOT/p-limits" 0.50 60 8 20971520)
  out=$(run_capacity_jq "$home" "$fakebin" --admit); rc=$?
  expect_code 0 "$rc" "admit without config"
  assert_equals '' "$out" "admit without config must change nothing"
  write_beat "$home/beat.json" ok 5.5 25.2 0.29 24.7 true "" 50
  cat > "$home/config/lane-capacity" <<CFG
4
min-avail-gb 5.2
min-disk-gb 60
max-load1 20
pressure-file $home/beat.json
reserve-flag $home/reserved.flag host reserved by the captain
CFG
  : > "$home/reserved.flag"
  out=$(run_capacity_jq "$home" "$fakebin")
  assert_contains "$out" 'capacity: free_lanes=0 reason=memory,disk,load,reserve,battery ' "every limit must be named in order"
  out=$(run_capacity_jq "$home" "$fakebin" --admit); rc=$?
  expect_code 75 "$rc" "admit under limits"
  assert_contains "$out" 'deferred: lane capacity of this home' "a deferral must print one deferred line"
  assert_contains "$out" 'memory: no room for a 0.5 GB lane (default): 5.5 GB available, 5.2 GB kept; disk: disk 50 GB free, under 60 GB; load: 24.7 over its max-load1 20; captain reserve: host reserved by the captain; on battery' \
    "the deferral must give every reason in words"
  write_beat "$home/beat.json" ok 13.5 25.2 0.29 2.0 false "" 500
  rm -f "$home/reserved.flag"
  out=$(run_capacity_jq "$home" "$fakebin" --admit); rc=$?
  expect_code 0 "$rc" "admit when clear"
  printf '1\n' > "$home/config/lane-capacity"
  out=$(run_capacity_jq "$home" "$fakebin" --admit); rc=$?
  expect_code 75 "$rc" "admit when full"
  assert_contains "$out" 'full: 1 of 1 lanes' "a full home must say so"
  printf '1\nbogus 1\n' > "$home/config/lane-capacity"
  out=$(run_capacity_jq "$home" "$fakebin" --admit); rc=$?
  expect_code 1 "$rc" "admit with invalid config"
  capacity_doc "$home" "$fakebin" | jq -e '.verdict.review_existing == false' >/dev/null ||
    fail 'an invalid capacity configuration advertised an admitted lane'
  pass "limits close lanes with named reasons, and --admit exits 0, 75, or 1"
}

test_publish_document() {
  local home fakebin rc doc mode i
  home=$(make_home publish 2 1)
  fakebin=$(make_probes "$TMP_ROOT/p-publish" 0.50 60 8 20971520)
  printf '%s\n' 34359738368 > "$fakebin/memsize"
  printf '%s\n' 1791484127 > "$fakebin/boottime"
  fm_write_meta "$home/state/ship-1.meta" "kind=ship" "mode=no-mistakes" "pr=https://github.com/o/r/pull/9"
  printf 'lanes-a\n' > "$home/.fm-secondmate-home"
  mkdir -p "$home/projects/alpha" "$home/projects/beta"
  touch "$home/state/.last-watcher-beat"
  run_capacity_jq "$home" "$fakebin" --publish >/dev/null; rc=$?
  expect_code 0 "$rc" "publish without config"
  jq -e '.cap.target == null and .limits.max_load1_per_core == 8' "$home/state/lane-capacity.json" >/dev/null ||
    fail "default capacity must be published without a lane cap"
  printf '6\nmin-avail-gb 4\n' > "$home/config/lane-capacity"
  FM_LANE_CAPACITY_PUBLISH_INTERVAL=0 run_capacity_jq "$home" "$fakebin" --publish >/dev/null; rc=$?
  expect_code 0 "$rc" "publish"
  doc=$(cat "$home/state/lane-capacity.json")
  assert_equals 'fm-lane-capacity.v1|lanes-a|2|1|ship-0,ship-1|6|ok|alpha,beta|probe|19.2|32|0.06|4|null|null' \
    "$(printf '%s\n' "$doc" | jq -r '[.schema,.home,.lanes.count,.lanes.pr_ready,(.lanes.ids | join(",")),.cap.target,.cap.status,(.projects | join(",")),.pressure.basis,.pressure.avail_gb,.pressure.total_gb,.pressure.runq_per_core,.limits.min_avail_gb,.limits.max_load1,.quota] | map(tostring) | join("|")')" \
    "the published document must carry lanes, cap, projects, and probe pressure"
  assert_equals 'true|4|not-configured|not-configured|1791484127|[1791484127]|true' \
    "$(printf '%s\n' "$doc" | jq -r '[.verdict.admit,.verdict.free_lanes,.reserve.flag,.captain,.boot_id,(.boots | tojson),(.watcher_beat_age_s < 60)] | map(tostring) | join("|")')" \
    "the published document must carry the verdict, boots, and watcher age"
  mode=$(stat -c %a "$home/state/lane-capacity.json" 2>/dev/null || /usr/bin/stat -f %Lp "$home/state/lane-capacity.json")
  assert_equals 600 "$mode" "the published document must be private"
  # A young document is not republished; a new boot is appended, ten kept.
  printf '%s\n' 1791500000 > "$fakebin/boottime"
  run_capacity_jq "$home" "$fakebin" --publish >/dev/null
  assert_equals '[1791484127]' "$(jq -c .boots "$home/state/lane-capacity.json")" "a young document must not be republished"
  # The default interval is minutes: one publication costs about a hundred processes.
  fm_touch_epoch "$(($(date +%s) - 120))" "$home/state/lane-capacity.json"
  run_capacity_jq "$home" "$fakebin" --publish >/dev/null
  assert_equals '[1791484127]' "$(jq -c .boots "$home/state/lane-capacity.json")" \
    "a two-minute-old document must not be republished under the default interval"
  i=1
  while [ "$i" -le 11 ]; do
    printf '%s\n' "$((1791500000 + i))" > "$fakebin/boottime"
    FM_LANE_CAPACITY_PUBLISH_INTERVAL=0 run_capacity_jq "$home" "$fakebin" --publish >/dev/null
    i=$((i + 1))
  done
  FM_LANE_CAPACITY_PUBLISH_INTERVAL=0 run_capacity_jq "$home" "$fakebin" --publish >/dev/null
  assert_equals '10|1791500002|1791500011' "$(jq -r '"\(.boots | length)|\(.boots[0])|\(.boots[-1])"' "$home/state/lane-capacity.json")" \
    "boots must append only on a new boot and keep the last ten"
  printf '6\nlanes 3\n' > "$home/config/lane-capacity"
  FM_LANE_CAPACITY_PUBLISH_INTERVAL=0 run_capacity_jq "$home" "$fakebin" --publish >/dev/null; rc=$?
  expect_code 0 "$rc" "publish with invalid config"
  assert_equals 'invalid|null|false' "$(jq -r '"\(.cap.status)|\(.cap.target)|\(.verdict.admit)"' "$home/state/lane-capacity.json")" \
    "an invalid config must be published as invalid"
  printf '6\n/var/run/fm-reserved.flag host\n' > "$home/config/lane-capacity"
  FM_LANE_CAPACITY_PUBLISH_INTERVAL=0 run_capacity_jq "$home" "$fakebin" --publish >/dev/null
  assert_equals 'config/lane-capacity: line 2: unknown key' "$(jq -r '.verdict.reasons | join(",")' "$home/state/lane-capacity.json")" \
    "an invalid config line must be published by its line and a fixed reason"
  assert_no_grep fm-reserved "$home/state/lane-capacity.json" "a config line's raw text must never be published"
  pass "publish is private, throttled, records boots, and publishes an invalid config as invalid"
}

test_captain_and_quota() {
  local home fakebin doc
  home=$(make_home captain 0 0)
  fakebin=$(make_probes "$TMP_ROOT/p-captain" 0.50 60 8 20971520)
  cat > "$fakebin/ioreg" <<SH
#!/usr/bin/env bash
echo "    | |   \\"HIDIdleTime\\" = \$(cat "$fakebin/idle-ns")"
SH
  cat > "$fakebin/quota-axi" <<'SH'
#!/usr/bin/env bash
echo '{"providers":[{"provider":"claude","quotaSemantics":{"effectiveAvailability":[{"scope":"model:x","runway":{"status":"exhausted_now"}},{"scope":"all_models","runway":{"status":"projected_exhaustion"}}]}}]}'
SH
  chmod +x "$fakebin/ioreg" "$fakebin/quota-axi"
  printf '3\ncaptain-idle 300\nquota-provider claude\n' > "$home/config/lane-capacity"
  printf '%s\n' 12000000000 > "$fakebin/idle-ns"
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals 'present|{"provider":"claude","runway":"projected_exhaustion"}' \
    "$(printf '%s\n' "$doc" | jq -c -r '"\(.captain)|\(.quota | tojson)"')" "recent input must read present, quota its all-models runway"
  printf '%s\n' 900000000000 > "$fakebin/idle-ns"
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals idle "$(printf '%s\n' "$doc" | jq -r .captain)" "old input must read idle"
  printf 'version: 2\nwords: |\n  gone\n' > "$home/state/.afk-contract"
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals away "$(printf '%s\n' "$doc" | jq -r .captain)" "an away record must read away"
  printf '%s\n' "$doc" > "$TMP_ROOT/captain-doc.json"
  assert_no_grep 900000 "$TMP_ROOT/captain-doc.json" "raw idle time must never be published"
  assert_no_grep HIDIdleTime "$TMP_ROOT/captain-doc.json" "raw idle input must never be published"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fakebin/quota-axi"
  rm -f "$home/state/.afk-contract"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fakebin/ioreg"
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals 'unknown|unknown' "$(printf '%s\n' "$doc" | jq -r '"\(.captain)|\(.quota.runway)"')" \
    "unreadable presence and quota must read unknown"
  pass "captain presence and quota runway publish derived words only, unknown when unreadable"
}

# start_watcher <home>: run the real watcher for that home in the background;
# the suite's cleanup stops it through the arm script.
start_watcher() {
  fm_test_track_watcher_state "$1/state"
  FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" FM_CONFIG_OVERRIDE="$1/config" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$ROOT/bin/fm-watch.sh" >/dev/null 2>&1 &
}

stop_watcher() {  # <home>
  FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" "$ROOT/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
}

test_watcher_publishes_with_or_without_a_cap() {
  local on off i
  on=$(make_home watch-on 1 0)
  off=$(make_home watch-off 1 0)
  printf '3\n' > "$on/config/lane-capacity"
  start_watcher "$on"
  start_watcher "$off"
  i=0
  while [ "$i" -lt 150 ] && { [ ! -s "$on/state/lane-capacity.json" ] || [ ! -s "$off/state/lane-capacity.json" ]; }; do
    sleep 0.1
    i=$((i + 1))
  done
  sleep 2
  stop_watcher "$on"
  stop_watcher "$off"
  jq -e '.cap.target == null and .limits.max_load1_per_core == 8' "$off/state/lane-capacity.json" >/dev/null ||
    fail "the watcher must publish the uncapped factory policy"
  # The verdict depends on this real host's probes, so only its presence is asserted.
  assert_equals 'fm-lane-capacity.v1|3|true' \
    "$(jq -r '"\(.schema)|\(.cap.target)|\(.verdict.admit | type == "boolean")"' "$on/state/lane-capacity.json" 2>/dev/null)" \
    "the opted-in watcher must publish this home's facts"
  pass "the watcher publishes lane facts for default and capped homes"
}

test_treehouse_wait_during_pause() {
  local home fakebin output doc state
  home=$(make_home pool-wait 0 0)
  state="$home/state"
  fakebin=$(make_probes "$TMP_ROOT/p-pool-wait" 0.50 60 8 20971520)
  printf '3\n' > "$home/config/lane-capacity"
  printf '1\nFleet pause\n' > "$state/.pause-general"
  printf '/private/projects/example\n%s\0' ready > "$state/ready.spawn-deferred"
  printf 'capacity\tcapacity\ttreehouse-slot-available\t1-1\t0\t0\tTreehouse pool is full\n' > "$state/ready.dispatch-wait"
  output=$(run_capacity "$home" "$fakebin")
  assert_contains "$output" 'example (ready): Treehouse pool is full' 'the report lost the project blocker during a pause'
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals 'ready|example|treehouse-pool' "$(jq -r '.project_waits[] | [.task,.project,.reason] | join("|")' <<< "$doc")" \
    "published capacity lost the deferred task's pool diagnosis"
  rm -f -- "$state/ready.spawn-deferred"
  doc=$(capacity_doc "$home" "$fakebin")
  assert_equals 0 "$(jq '.project_waits | length' <<< "$doc")" 'a finished dispatch left a stale project blocker'
  pass 'capacity reports the observed project blocker alongside home admission'
}

test_repeated_memory_refusal() (
  local home fakebin brief fixture rc out
  home=$(make_home repeated-memory 0 0)
  fakebin=$(make_probes "$TMP_ROOT/probe-memory" 0.30 70 4 20971520)
  brief="$home/data/assignment/brief.md"
  mkdir -p "$home/data/assignment"
  printf 'Task\n' >"$brief"
  printf '2\n' >"$home/config/lane-capacity"
  printf '/project\nassignment\0--scout\0' >"$home/state/assignment.spawn-deferred"
  printf 'machine: critical memory contention\n' >"$home/state/assignment.spawn-deferred.reason"
  mv "$fakebin/df" "$fakebin/measure-disk" || fail 'cannot prepare disk probe'
  cat > "$fakebin/df" <<'SH'
#!/usr/bin/env bash
touch "$FM_HOME/checked-disk"
exec "${0%/*}/measure-disk" "$@"
SH
  chmod +x "$fakebin/df"
  fixture="$home/pressure.json"
  export FM_HOME="$home" FM_USAGE_PROFILE=occasional FM_GOVERNOR_FIXTURE="$fixture"
  export FM_GOVERNOR_DIR="$home/pool-low" FM_GOVERNOR_OWNER=assignment
  export FM_SPAWN_DEFERRED_RETRY=1 FM_AUTODISPATCH=1 PATH="$fakebin:$BASE_PATH"
  printf '{"hardware":{"cores":4,"memory":8589934592,"swap":0},"sample":{"outside":0,"runnable":1,"available":268435456,"swapin":0,"pressure_level":1}}\n' >"$fixture"
  rc=0
  out=$("$CAPACITY" --admit --task-brief "$brief" 2>&1) || rc=$?
  expect_code 75 "$rc" "memory refusal disappeared: $out"
  assert_contains "$out" 'machine: critical memory contention' 'memory reason lost'
  assert_absent "$home/checked-disk" 'an unchanged refusal scanned the host again'
  rc=0
  FM_GOVERNOR_OWNER=other "$CAPACITY" --admit --task-brief "$brief" >/dev/null 2>&1 || rc=$?
  expect_code 75 "$rc" 'another task bypassed the actual capacity limit'
  assert_present "$home/checked-disk" 'another task inherited the saved refusal'
  rm "$home/checked-disk"
  printf '{"hardware":{"cores":4,"memory":8589934592,"swap":0},"sample":{"outside":0,"runnable":1,"available":6442450944,"swapin":0,"pressure_level":1}}\n' >"$fixture"
  export FM_GOVERNOR_DIR="$home/pool-recovered"
  "$CAPACITY" --admit --task-brief "$brief" || fail 'recovered memory stayed blocked'
  assert_present "$home/checked-disk" 'memory recovery bypassed full admission'
  python3 -B "$ROOT/bin/fm-governor.py" status --json |
    jq -e '[.units[]|select(.owner=="assignment")]|length==1' >/dev/null ||
    fail 'the retry did not hold exactly one actual reservation'
  pass 'a repeated memory veto avoids the full scan, then live recovery passes all checks and reserves once'
)

if [ "${FM_TEST_ONLY:-}" = repeated-memory ]; then test_repeated_memory_refusal; exit $?; fi
if [ "${FM_TEST_ONLY:-}" = parked-lanes ]; then
  test_parked_worker_releases_lane && test_herdr_lanes_read_one_pane_listing
  exit $?
fi
test_repeated_memory_refusal
test_treehouse_wait_during_pause
test_configured_load_admission
test_test_queue_admission
test_governor_replaces_hand_set_thresholds
test_parked_worker_releases_lane
test_no_target_does_not_limit_running_lanes
test_no_target_applies_host_constraints
test_factory_load_per_core
test_local_policy_override
test_target_yields_open_lanes_and_full
test_host_constraints_close_lanes
test_unavailable_probes_degrade
test_invalid_target_is_reported
test_config_keys_parse_and_refuse_guessing
test_fresh_beat_replaces_probes
test_late_stale_missing_and_malformed_beats
test_several_pressure_files
test_beat_with_missing_fields
test_memory_counts_the_lanes_that_fit
test_lane_footprint_is_measured_from_live_lanes
test_lane_footprint_counts_shared_memory_once
test_herdr_lanes_read_one_pane_listing
test_limits_and_admit
test_publish_document
test_captain_and_quota
test_watcher_publishes_with_or_without_a_cap
test_real_host_smoke

echo '# all fm-capacity tests passed'
