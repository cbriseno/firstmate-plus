#!/usr/bin/env bash
# Behavior tests for project capacity admission: a project that declares how
# many workers it admits at once on this machine never gets a fresh worker
# launched beyond that number (bin/fm-project-capacity-lib.sh owns the
# contract; bin/fm-spawn.sh runs the check).
#
# Every case drives the real bin/fm-spawn.sh against a real project clone with
# an origin, fake tmux and treehouse binaries that log every call, and a real
# markdown backlog when tasks-axi is installed. A deferred spawn is judged by
# what it left behind - no task record, no rendered launch brief, no endpoint,
# no worktree allocation, and a backlog item still queued - never by wording
# alone.
set -u

# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"

unset TASKS_AXI_BACKEND || :

SPAWN="$ROOT/bin/fm-spawn.sh"
TEARDOWN="$ROOT/bin/fm-teardown.sh"
TMP_ROOT=$(fm_test_tmproot fm-project-capacity)
DEFER_EXIT=75
HAVE_TASKS_AXI=0
command -v tasks-axi >/dev/null 2>&1 && HAVE_TASKS_AXI=1

# --- fixture ----------------------------------------------------------------

write_brief() {  # <home> <id>
  mkdir -p "$1/data/$2"
  cat > "$1/data/$2/brief.md" <<EOF
# Task
## Captain's intent
Run the project's heavy suite for $2.

## Firstmate spec
Exercise project capacity admission.

# Definition of done
Delivery contract: mode=no-mistakes
EOF
}

# A Firstmate home with its own backlog (when tasks-axi is installed) and a
# brief for every named task.
make_home() {  # <home> [task-id...]
  local home=$1 id
  shift
  mkdir -p "$home/state" "$home/config" "$home/data" "$home/projects"
  touch "$home/state/.last-watcher-beat"
  printf '%s\n' codex > "$home/config/crew-harness"
  if [ "$HAVE_TASKS_AXI" = 1 ]; then
    printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' \
      > "$home/data/backlog.md"
    cat > "$home/.tasks.toml" <<'EOF'
backend = "markdown"

[markdown]
path = "data/backlog.md"
EOF
  fi
  for id in "$@"; do
    write_brief "$home" "$id"
    add_item "$home" "$id"
  done
}

# A case: one home, a project clone with an origin, and fake tmux/treehouse
# that record every call so a deferral can be proved to have created nothing.
make_case() {  # <name> [task-id...]
  local name=$1 case_dir fakebin
  shift
  case_dir="$TMP_ROOT/$name"
  mkdir -p "$case_dir"
  fakebin=$(fm_fakebin "$case_dir")
  : > "$case_dir/calls.log"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_FAKE_CALL_LOG"
window_file="$FM_FAKE_CALL_LOG.window"
hold_spawn() {
  local hold=$1 i=0
  : > "$hold.reached"
  while [ ! -f "$hold.release" ]; do
    i=$((i + 1))
    [ "$i" -lt "${FM_FAKE_HOLD_TICKS:-400}" ] || return 1
    sleep 0.05
  done
}
case "$*" in
  *"#{pane_current_path}"*)
    # A spawn that is told to hold waits here, after its capacity check and
    # while it still holds the project lock, until the test releases it.
    if [ -n "${FM_FAKE_HOLD:-}" ]; then
      hold_spawn "$FM_FAKE_HOLD" || exit 1
    fi
    printf '%s\n' "${FM_FAKE_PANE_PATH:-}"
    exit 0
    ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n' ;;
  # The simulated agent reaches its brief. An empty capture would queue
  # a startup-dialog notice that wakes the watcher ahead of the replay.
  capture-pane) printf '%s\n' 'esc to interrupt' ;;
  send-keys)
    if [ -n "${FM_FAKE_REPLAY_HOLD:-}" ] && [[ "$*" = *':fm-task-b '* ]] &&
       [ -f "$FM_FAKE_REPLAY_META" ]; then
      hold_spawn "$FM_FAKE_REPLAY_HOLD" || exit 1
    fi
    ;;
  list-windows) [ ! -s "$window_file" ] || cat "$window_file" ;;
  new-window)
    name=
    previous=
    for arg in "$@"; do
      [ "$previous" = -n ] && name=$arg
      previous=$arg
    done
    grep -Fqx -- "$name" "$window_file" 2>/dev/null || printf '%s\n' "$name" >> "$window_file"
    case "$name" in
      fm-*)
        # The fake agent has no session hook and has emitted no transcript.
        task_data="${FM_DATA_OVERRIDE:-$FM_HOME/data}/${name#fm-}"
        mkdir -p "$task_data" && touch "$task_data/sessions.jsonl" || exit 1
        ;;
    esac
    ;;
  kill-window)
    target=
    previous=
    for arg in "$@"; do
      [ "$previous" = -t ] && target=$arg
      previous=$arg
    done
    target=${target##*:}
    target=${target#=}
    grep -Fvx -- "$target" "$window_file" 2>/dev/null > "$window_file.tmp" || true
    mv "$window_file.tmp" "$window_file"
    ;;
esac
exit 0
SH
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
printf 'treehouse %s\n' "$*" >> "$FM_FAKE_CALL_LOG"
exit 0
SH
  chmod +x "$fakebin/tmux" "$fakebin/treehouse"
  fm_fake_exit0 "$fakebin" gh gh-axi no-mistakes
  fm_git_init_commit "$case_dir/project"
  fm_git_add_origin "$case_dir/project" "$case_dir/project.origin.git"
  fm_git_init_commit "$case_dir/other-project"
  fm_git_add_origin "$case_dir/other-project" "$case_dir/other-project.origin.git"
  make_home "$case_dir/home" "$@"
  printf '%s\n' "$case_dir"
}

add_item() {  # <home> <id>
  [ "$HAVE_TASKS_AXI" = 1 ] || return 0
  tasks-axi add "$2" "item for $2" --kind ship --file "$1/data/backlog.md" >/dev/null
}

row_state() {  # <home> <id>
  tasks-axi show "$2" --file "$1/data/backlog.md" 2>/dev/null |
    sed -n 's/^  state: *//p' | head -1
}

declare_capacity() {  # <home> <line>...
  local home=$1
  shift
  printf '%s\n' "$@" > "$home/config/project-capacity"
}

# A live worker already on a project: the record shape bin/fm-spawn.sh
# publishes, with its backlog item In flight so cleanup can close it.
write_live() {  # <home> <id> <project-dir> [extra-line...]
  local home=$1 id=$2 project=$3
  shift 3
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" \
    "endpoint_task_id=$id" \
    "worktree=$home/absent-worktree-$id" \
    "project=$project" \
    "harness=codex" \
    "kind=ship" \
    "mode=no-mistakes" \
    "yolo=off" \
    "spawn_gen=s-$id" \
    "$@"
  if [ "$HAVE_TASKS_AXI" = 1 ]; then
    add_item "$home" "$id"
    tasks-axi start "$id" --file "$home/data/backlog.md" >/dev/null
  fi
}

# One isolated worktree per spawn, so every admitted launch has its own copy.
new_worktree() {  # <case-dir> <name>
  git -C "$1/project" worktree add --quiet -b "wt-$2" "$1/wt-$2"
  printf '%s\n' "$1/wt-$2"
}

run_spawn() {  # <case-dir> <home> <pane-path> <args...>
  local case_dir=$1 home=$2 pane=$3
  shift 3
  FM_ROOT_OVERRIDE='' FM_HOME="$home" \
    FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' FM_PROJECTS_OVERRIDE='' FM_CONFIG_OVERRIDE='' \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" FM_BACKEND=tmux \
    FM_FAKE_PANE_PATH="$pane" FM_FAKE_CALL_LOG="$case_dir/calls.log" \
    PATH="$case_dir/fakebin:$PATH" \
    "$SPAWN" "$@" --model codex-test --effort high 2>&1
}

spawn_ship() {  # <case-dir> <id> [pane-path]
  local case_dir=$1 id=$2 pane=${3:-}
  [ -n "$pane" ] || pane=$(new_worktree "$case_dir" "$id")
  run_spawn "$case_dir" "$case_dir/home" "$pane" "$id" "$case_dir/project" --mode no-mistakes --yolo off
}

# Everything a deferred spawn must not have created for <id>; <worktrees-before>
# is worktree_list taken before the spawn.
assert_nothing_created() {  # <case-dir> <home> <id> <calls-before> <worktrees-before>
  local case_dir=$1 home=$2 id=$3 before=$4 worktrees=$5 calls
  assert_absent "$home/state/$id.meta" "a deferred spawn published a task record for $id"
  assert_absent "$home/data/$id/launch-brief.md" "a deferred spawn rendered a launch brief for $id"
  # Admission may list existing endpoints while sizing their lanes.
  calls=$(tail -n "+$((before + 1))" "$case_dir/calls.log" | grep -v '^list-windows ' || true)
  [ -z "$calls" ] || fail "a deferred spawn touched the terminal or worktree pool for $id: $calls"
  assert_equals "$worktrees" "$(worktree_list "$case_dir")" "a deferred spawn left a git worktree for $id"
  if [ "$HAVE_TASKS_AXI" = 1 ]; then
    [ "$(row_state "$home" "$id")" = queued ] ||
      fail "a deferred spawn moved $id's backlog item: $(row_state "$home" "$id")"
  fi
}

call_count() { wc -l < "$1/calls.log" | tr -d ' '; }

worktree_list() { git -C "$1/project" worktree list --porcelain; }

capacity_watch() {  # <case-dir>
  local home="$1/home" meta pane
  make_fake_crew_state "$1/fakebin" >/dev/null
  # The pane path the watcher's own replay of a deferred spawn reports.
  CAPACITY_WATCH_RUN=$((${CAPACITY_WATCH_RUN:-0} + 1))
  pane=$(new_worktree "$1" "retry-$CAPACITY_WATCH_RUN")
  for meta in "$home/state"/*.meta; do
    [ -f "$meta" ] || continue
    sed -n 's/^window=firstmate://p' "$meta"
  done > "$1/calls.log.window"
  fm_test_track_watcher_state "$home/state"
  touch "$home/state/.last-check" "$home/state/.last-heartbeat"
  watch_bg "$home/state" "$1/fakebin" "$home/watch.out" env \
    FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" FM_DIAGNOSTICS=0 FM_BACKEND=tmux \
    FM_ROOT_OVERRIDE="$ROOT" TMUX="fake,1,0" FM_FAKE_PANE_PATH="$pane" \
    FM_FAKE_CALL_LOG="$1/calls.log" FM_FAKE_CREW_STATE='state: working · source: fixture · active holder' \
    2> "$home/watch.err"
}

expect_capacity_wake() {  # <home> <pid> <task-id> [poll ticks]
  local home=$1 pid=$2 id=$3 limit=${4:-900} i
  local state="$1/state" notice="check: capacity available: launched deferred task $3 with its original dispatch"
  wait_for_exit "$pid" "$limit" || fail "capacity watcher did not wake: $(cat "$home/watch.err")"
  assert_contains "$(cat "$home/watch.out")" 'check:' "the watcher exited without offering a check wake"
  # The foreground can offer the generic recovery wake before the ready-work
  # stage surfaces its specific message. The durable row carries the reason.
  awk -F '\t' -v key="spawn-deferred-$id" -v notice="$notice" '
    $3 == "check" && $4 == key && $5 == notice { found = 1 }
    END { exit !found }
  ' "$state/.wake-queue" || fail "launch wake was not queued for $id: $(cat "$home/watch.out" "$state/.wake-queue")"
  assert_present "$state/$id.meta" "the watcher's replayed dispatch published no worker record"
  assert_absent "$state/$id.spawn-deferred" "the replayed reminder was not retired"
  # Collection appends the wake before clearing the wait in the fleet ledger.
  for ((i=0; i<limit; i++)); do
    [ -e "$state/.spawn-retry-result-$id" ] || return 0
    sleep 0.1
  done
  fail "the watcher did not finish collecting the replay of $id"
}

# --- cases ------------------------------------------------------------------

# The reported incident's shape before any declaration: the project is already
# busy, and nothing caps a further launch. Absent a declaration that stays true.
test_undeclared_capacity_keeps_dispatch_uncapped() {
  local case_dir home out rc=0
  case_dir=$(make_case undeclared task-c)
  home="$case_dir/home"
  write_live "$home" live-a "$case_dir/project"
  write_live "$home" live-b "$case_dir/project"
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "an undeclared project refused a spawn: $out"
  assert_contains "$out" "spawned task-c" "an undeclared project did not launch the worker"
  assert_present "$home/state/task-c.meta" "an undeclared project's spawn published no record"
  pass "a project with no declared capacity keeps today's uncapped dispatch"
}

test_default_load_defers_and_recovers() {
  local case_dir home fakebin before worktrees out hold pane first i rc=0
  case_dir=$(make_case factory-load task-a task-b)
  home="$case_dir/home"
  fakebin="$case_dir/fakebin"
  cat > "$fakebin/getconf" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = _NPROCESSORS_ONLN ]; then echo 4; else exec /usr/bin/getconf "$@"; fi
SH
  cat > "$fakebin/cat" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = /proc/loadavg ]; then
  exec /bin/cat "${0%/*}/load"
fi
exec /bin/cat "$@"
SH
  cat > "$fakebin/sysctl" <<'SH'
#!/usr/bin/env bash
case "${2:-}" in
  vm.loadavg) printf '{ %s }\n' "$(/bin/cat "${0%/*}/load")" ;;
  kern.memorystatus_level) echo 75 ;;
  hw.memsize) echo 34359738368 ;;
  *) exec /usr/sbin/sysctl "$@" ;;
esac
SH
  cat > "$fakebin/awk" <<'SH'
#!/usr/bin/env bash
if [ "${!#}" = /proc/meminfo ]; then echo '75 24.00 32.00'; else exec /usr/bin/awk "$@"; fi
SH
  cat > "$fakebin/df" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -Pk ]; then
  printf 'Filesystem 1024-blocks Used Available Capacity Mounted\n/dev/fake 999999999 1 20971520 1%% /\n'
else
  exec /bin/df "$@"
fi
SH
  chmod +x "$fakebin/getconf" "$fakebin/cat" "$fakebin/sysctl" "$fakebin/awk" "$fakebin/df"
  write_live "$home" existing "$case_dir/project"
  printf '32.00 1.00 1.00\n' > "$fakebin/load"
  before=$(call_count "$case_dir")
  worktrees=$(worktree_list "$case_dir")
  out=$(spawn_ship "$case_dir" task-a "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "the default load brake did not defer the real launcher: $out"
  assert_contains "$out" 'load 32.00 on 4 cores reaches 8 per core' "the deferral must name host load"
  assert_nothing_created "$case_dir" "$home" task-a "$before" "$worktrees"
  assert_present "$home/state/task-a.spawn-deferred" "the original dispatch must be preserved"
  printf '31.99 1.00 1.00\n' > "$fakebin/load"
  hold="$case_dir/hold"
  pane=$(new_worktree "$case_dir" task-a)
  FM_FAKE_HOLD="$hold" spawn_ship "$case_dir" task-a "$pane" > "$case_dir/a.out" 2>&1 &
  first=$!
  i=0
  while [ ! -f "$hold.reached" ]; do
    i=$((i + 1))
    [ "$i" -lt 400 ] || fail "load recovery must allow the old request: $(cat "$case_dir/a.out")"
    sleep 0.05
  done
  rc=0
  out=$(spawn_ship "$case_dir" task-b "$case_dir/unused") || rc=$?
  : > "$hold.release"
  wait "$first" || fail "the admitted request failed: $(cat "$case_dir/a.out")"
  [ "$rc" -ne 0 ] || fail "the simultaneous request bypassed task-set admission: $out"
  assert_absent "$home/state/task-b.meta" "a simultaneous request must wait for its turn"
  out=$(spawn_ship "$case_dir" task-b) || fail "checking the next request must admit with headroom: $out"
  assert_present "$home/state/existing.meta" "an existing lane must survive recovery"
  assert_present "$home/state/task-a.meta" "the deferred request must start when the host recovers"
  assert_present "$home/state/task-b.meta" "the next request must start with headroom"
  pass "the default policy defers a real dispatch and serializes competing admission requests after load recovers"
}

if [ "${FM_PROJECT_CAPACITY_CASE:-}" = factory-load ]; then
  test_default_load_defers_and_recovers
  exit $?
fi

test_order_during_pause_uses_normal_capacity() {
  local dir home pane rc=0 out
  dir=$(make_case pause-order task-c)
  home="$dir/home"
  pane=$(new_worktree "$dir" task-c)
  declare_capacity "$home" "project 1"
  write_live "$home" other "$dir/project"
  printf '123\nhold queue\n' > "$home/state/.pause-general"
  out=$(run_spawn "$dir" "$home" "$pane" --during-pause task-c "$dir/project" --mode no-mistakes --yolo off) || rc=$?
  expect_code 75 "$rc" "ordered worker ignores full project: $out"
  assert_contains "$out" 'already hold a place' 'worker reached the project capacity gate'
  [ "$(cat "$home/state/.pause-general")" = $'123\nhold queue\ntask-c' ] || fail 'order changed unrelated pause state'
  if tr '\0' '\n' < "$home/state/task-c.spawn-deferred" | grep -Fxq -- --during-pause; then
    fail 'a future automatic replay could regrant a revoked order'
  fi
  rm -f "$home/state/other.meta"
  out=$(run_spawn "$dir" "$home" "$pane" task-c "$dir/project" --mode no-mistakes --yolo off) || fail "$out"
  assert_contains "$out" 'spawned task-c' 'ordered worker did not launch with a free slot during pause'
  pass 'a directed dispatch survives deferral and launches while the rest of the fleet stays paused'
}

test_available_capacity_admits_the_worker() {
  local case_dir home out rc=0
  case_dir=$(make_case available task-c)
  home="$case_dir/home"
  declare_capacity "$home" "# heavy suite serves two workers" "project 2" "other-project 1"
  write_live "$home" live-a "$case_dir/project"
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "a spawn with a free place was refused: $out"
  assert_contains "$out" "spawned task-c" "a spawn with a free place did not launch"
  assert_not_contains "$out" "deferred:" "a spawn with a free place reported a deferral"
  if [ "$HAVE_TASKS_AXI" = 1 ]; then
    [ "$(row_state "$home" task-c)" = in_flight ] || fail "an admitted spawn did not move its item In flight"
  fi
  pass "a spawn is admitted while its project still has a free place"
}

test_exhausted_capacity_defers_without_leaving_anything_behind() {
  local case_dir home out rc=0 before worktrees pid reason
  case_dir=$(make_case exhausted task-c)
  home="$case_dir/home"
  touch "$home/config/fleet-ledger"
  declare_capacity "$home" "project 2"
  write_live "$home" live-a "$case_dir/project"
  write_live "$home" live-b "$case_dir/project"
  before=$(call_count "$case_dir")
  worktrees=$(worktree_list "$case_dir")
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a spawn beyond capacity was not deferred: $out"
  assert_contains "$out" "deferred: project project admits 2 worker(s) at once on this machine ($home/config/project-capacity) and 2 already hold a place (live-a, live-b)" \
    "the deferral did not name the capacity and its holders"
  assert_contains "$out" "task task-c was not launched and its backlog item stays queued" \
    "the deferral did not say the task stays queued"
  assert_nothing_created "$case_dir" "$home" task-c "$before" "$worktrees"
  jq -e 'select(.event == "task.dispatch_wait" and .task == "task-c" and .value.project_limit == 2)' "$home/state/fleet-ledger.jsonl" >/dev/null || fail "deferral event missing"
  reason='project project admits 2 worker(s) at once on this machine and 2 already hold a place'
  jq -e --arg r "$reason" 'select(.event == "task.dispatch_wait" and .task == "task-c" and .value.reason == $r)' "$home/state/fleet-ledger.jsonl" >/dev/null || fail "deferral event lost its cause"
  assert_equals "$reason" "$(cat "$home/state/task-c.spawn-deferred.reason")" "project deferral did not record its cause for the task"
  capacity_watch "$case_dir"; pid=$!
  wait_poll_cycle "$home/state" "$pid" || fail "watcher did not stay quiet at full project capacity"
  assert_present "$home/state/task-c.spawn-deferred" "project deferral has no persistent retry reminder"
  rm -f -- "$home/state/live-b.meta"
  expect_capacity_wake "$home" "$pid" task-c
  assert_absent "$home/state/task-c.spawn-deferred.reason" "a launched task kept its deferral cause"
  jq -e 'select(.event == "task.dispatch_wait" and .task == "task-c" and .value == {})' "$home/state/fleet-ledger.jsonl" >/dev/null || fail "deferral clear event missing"
  pass "a spawn beyond capacity is deferred before any record, brief, endpoint, worktree, or backlog move exists"
}

# Event-only acceptance starts the watcher after releasing capacity, so the
# preexisting full-capacity quiet assertion remains independently enforced above.
test_dispatch_wait_events() {
  local case_dir home out rc=0 before worktrees pid
  case_dir=$(make_case dispatch-events task-c)
  home="$case_dir/home"
  mkdir -p "$home/lavish"
  printf '%s\n' '{"sessions":[]}' > "$home/lavish/state.json"
  touch "$home/config/fleet-ledger"
  declare_capacity "$home" "project 1"
  write_live "$home" live-a "$case_dir/project"
  before=$(call_count "$case_dir"); worktrees=$(worktree_list "$case_dir")
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "event case did not defer: $out"
  assert_nothing_created "$case_dir" "$home" task-c "$before" "$worktrees"
  if [ "${FM_PROJECT_CAPACITY_TEST_EVENTS:-1}" != clear ]; then
    jq -e 'select(.event == "task.dispatch_wait" and .task == "task-c" and .value.project_limit == 1)' "$home/state/fleet-ledger.jsonl" >/dev/null || fail "deferral event missing"
  fi
  if [ "${FM_PROJECT_CAPACITY_TEST_EVENTS:-1}" = start ]; then
    pass "spawn publishes its capacity deferral event"; return
  fi
  rm -f -- "$home/state/live-a.meta"
  # This case waits for the capacity event, independently of host disk pressure.
  date +%s > "$home/state/.cleanup-low-disk"
  LAVISH_AXI_STATE_DIR="$home/lavish" FM_PROCEVENT_CLAIM_ROOT="$home/claims" capacity_watch "$case_dir"; pid=$!
  expect_capacity_wake "$home" "$pid" task-c
  jq -e 'select(.event == "task.dispatch_wait" and .task == "task-c" and .value == {})' "$home/state/fleet-ledger.jsonl" >/dev/null || fail "deferral clear event missing"
  pass "spawn publishes the capacity wait and watcher publishes its removal"
}

# The capacity is the last field, so a project whose clone directory name holds
# spaces can be declared. An indented '#' line is still a comment.
test_spaced_project_name_is_declared() {
  local case_dir home spaced out rc=0
  case_dir=$(make_case spaced task-c)
  home="$case_dir/home"
  spaced="$case_dir/my  heavy project"
  git clone -q "$(git -C "$case_dir/project" remote get-url origin)" "$spaced"
  fm_git_config_identity "$spaced"
  declare_capacity "$home" "   # my  heavy project 9" "my  heavy project 1" "project 5"
  write_live "$home" live-a "$spaced"
  out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" task-c "$spaced" --mode no-mistakes --yolo off) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a project whose name holds spaces was not capped by its declaration: $out"
  assert_contains "$out" "deferred: project my  heavy project admits 1 worker(s) at once" \
    "the deferral did not use the spaced project's declared capacity"
  assert_absent "$home/state/task-c.meta" "the deferred spaced-name spawn published a record"
  pass "a project name with spaces is declared by taking the capacity from the last field"
}

# A clone directory may be named with a leading '#'. That name is declared when
# the '#' is written against the rest of the name and the line ends with the
# capacity. A '#' followed by whitespace stays a comment even when the line
# ends with a number, and a '#' note that is not a capacity stays a comment.
test_hash_prefixed_project_name_is_declared() {
  local case_dir home hashed spaced out rc=0 wt
  case_dir=$(make_case hash-name task-c task-d)
  home="$case_dir/home"
  hashed="$case_dir/#hash-project"
  spaced="$case_dir/# serves"
  git clone -q "$(git -C "$case_dir/project" remote get-url origin)" "$hashed"
  fm_git_config_identity "$hashed"
  git clone -q "$(git -C "$case_dir/other-project" remote get-url origin)" "$spaced"
  fm_git_config_identity "$spaced"
  declare_capacity "$home" "# serves 2" "#not-a-capacity" "#hash-project 1"
  write_live "$home" live-a "$hashed"
  out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" task-c "$hashed" --mode no-mistakes --yolo off) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a project whose name begins with # was not capped by its declaration: $out"
  assert_contains "$out" "deferred: project #hash-project admits 1 worker(s) at once" \
    "the deferral did not use the hash-prefixed project's declared capacity"
  assert_absent "$home/state/task-c.meta" "the deferred hash-prefixed spawn published a record"

  write_live "$home" live-b "$spaced"
  write_live "$home" live-c "$spaced"
  git -C "$spaced" worktree add --quiet -b wt-d "$case_dir/wt-d"
  wt="$case_dir/wt-d"
  rc=0
  out=$(run_spawn "$case_dir" "$home" "$wt" task-d "$spaced" --mode no-mistakes --yolo off) || rc=$?
  expect_code 0 "$rc" "a '#' comment that ends with a number was read as a capacity: $out"
  assert_contains "$out" "spawned task-d" "a project whose declaration line is a comment did not stay uncapped"
  pass "a project name beginning with # is declared, and a # comment stays a comment"
}

# A home reached through a symlink is still one home: its workers hold one
# place each, not one per spelling of its state directory.
test_symlinked_home_counts_each_worker_once() {
  local case_dir home out rc=0
  case_dir=$(make_case symlinked-home task-c)
  home="$case_dir/home"
  ln -s "$home" "$case_dir/home-link"
  declare_capacity "$home" "project 2"
  write_live "$home" live-a "$case_dir/project"
  out=$(run_spawn "$case_dir" "$case_dir/home-link" "$(new_worktree "$case_dir" task-c)" \
    task-c "$case_dir/project" --mode no-mistakes --yolo off) || rc=$?
  expect_code 0 "$rc" "a spawn through a symlinked home counted its own worker twice: $out"
  assert_contains "$out" "spawned task-c" "a spawn through a symlinked home did not launch"
  assert_contains "$(cat "$home/data/task-c/launch-brief.md")" \
    "progress to $home/data/task-c/progress-input.json" \
    "the launch contract did not render a physical progress data path"
  pass "a home reached through a symlink counts each of its workers once"
}

# A fresh spawn that restarts an existing task id replaces that task's own
# record, so the record does not hold a place against it. Any other task on the
# project still sees that record as a holder.
test_restart_does_not_count_its_own_record() {
  local case_dir home out rc=0
  case_dir=$(make_case restart task-c task-d)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  fm_write_meta "$home/state/task-c.meta" \
    "window=firstmate:fm-task-c" \
    "project=$case_dir/project" \
    "kind=ship"
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  assert_not_contains "$out" "deferred:" "a restart was deferred by its own record"
  [ "$rc" -ne "$DEFER_EXIT" ] || fail "a restart exited with the deferral code: $out"
  rc=0
  out=$(spawn_ship "$case_dir" task-d "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "another task ignored the restarted task's place: $out"
  assert_contains "$out" "1 already hold a place (task-c)" "another task did not count the restarted task"
  pass "a restart of a task id does not count that task's own record"
}

# A place frees when a worker records its ready PR and when a task is cleaned
# up; each release admits exactly one more worker.
test_release_frees_a_place() {
  local case_dir home out rc=0
  case_dir=$(make_case release task-c task-d)
  home="$case_dir/home"
  declare_capacity "$home" "project 2"
  write_live "$home" live-a "$case_dir/project"
  write_live "$home" live-b "$case_dir/project"
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "the full project admitted a worker: $out"

  # PR handoff: the line bin/fm-pr-check.sh records for a ready PR.
  printf 'pr=%s\n' "https://github.com/o/r/pull/7" >> "$home/state/live-a.meta"
  rc=0
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "a recorded PR handoff did not free a place: $out"
  rc=0
  out=$(spawn_ship "$case_dir" task-d "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "one freed place admitted two workers: $out"
  assert_contains "$out" "2 already hold a place (live-b, task-c)" "the new worker did not take the freed place"

  # Cleanup: the real teardown removes the record, which frees its place.
  rc=0
  out=$(FM_ROOT_OVERRIDE='' FM_HOME="$home" FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' FM_CONFIG_OVERRIDE='' \
    FM_FAKE_CALL_LOG="$case_dir/calls.log" PATH="$case_dir/fakebin:$PATH" \
    "$TEARDOWN" live-b 2>&1) || rc=$?
  expect_code 0 "$rc" "cleanup of a live worker failed: $out"
  assert_absent "$home/state/live-b.meta" "cleanup left the worker's record"
  rc=0
  out=$(spawn_ship "$case_dir" task-d) || rc=$?
  expect_code 0 "$rc" "cleanup did not free a place: $out"
  pass "a recorded PR handoff or a cleanup each frees exactly one place"
}

# Only workers on the same project identity hold places: a secondmate record, a
# record for another project, and a scout on another project are ignored, while
# a scout and a legacy record without kind= on this project count.
test_occupancy_counts_only_this_projects_workers() {
  local case_dir home out rc=0
  case_dir=$(make_case occupancy task-c)
  home="$case_dir/home"
  declare_capacity "$home" "project 3"
  write_live "$home" scout-a "$case_dir/project"
  sed -i.bak 's/^kind=ship$/kind=scout/' "$home/state/scout-a.meta" && rm -f "$home/state/scout-a.meta.bak"
  fm_write_meta "$home/state/legacy-b.meta" "window=firstmate:fm-legacy-b" "project=$case_dir/project"
  write_live "$home" other-c "$case_dir/other-project"
  fm_write_meta "$home/state/mate-d.meta" "window=remote:mate-d" "project=$case_dir/project" "kind=secondmate"
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "records outside this project's workers took a place: $out"
  rc=0
  write_brief "$home" task-e
  add_item "$home" task-e
  out=$(spawn_ship "$case_dir" task-e "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "the third worker on the project was not counted: $out"
  assert_contains "$out" "3 already hold a place (legacy-b, scout-a, task-c)" \
    "occupancy counted the wrong records"
  pass "only this project's ship and scout records hold places"
}

# Capacity belongs to the machine: a local secondmate home's workers on a
# separate clone of the same origin count, the declaration comes from the root
# home even when the secondmate spawns, and a remote home's workers never count.
test_capacity_is_shared_by_every_local_home() {
  local case_dir root mate out rc=0 mate_project
  case_dir=$(make_case machine)
  root="$case_dir/home"
  mate="$case_dir/mate"
  make_home "$mate" task-m
  mate_project="$mate/projects/project"
  git clone -q "$(git -C "$case_dir/project" remote get-url origin)" "$mate_project"
  fm_git_config_identity "$mate_project"
  printf '%s\n' schema=fm-secondmate-parent.v1 route=local "parent_home=$root" > "$mate/.fm-secondmate-parent"
  printf -- '- mate - a local mate (home: %s; scope: project work; projects: project; added 2026-09-01)\n' "$mate" \
    > "$root/data/secondmates.md"
  printf -- '- far - a remote mate (host: far.example; root: /srv/fm; home: %s/remote-home; scope: other; projects: project; added 2026-09-01)\n' "$case_dir" \
    >> "$root/data/secondmates.md"
  mkdir -p "$case_dir/remote-home/state"
  fm_write_meta "$case_dir/remote-home/state/far-x.meta" "window=w" "project=$case_dir/project" "kind=ship"
  declare_capacity "$root" "project 1"
  write_live "$root" live-a "$case_dir/project"
  git -C "$mate_project" worktree add --quiet -b wt-m "$case_dir/wt-m"
  out=$(run_spawn "$case_dir" "$mate" "$case_dir/wt-m" task-m "$mate_project" --mode no-mistakes --yolo off) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a local secondmate launched past the machine's capacity: $out"
  assert_contains "$out" "admits 1 worker(s) at once on this machine ($root/config/project-capacity) and 1 already hold a place (live-a in $root)" \
    "the secondmate did not count the root home's worker against the root's declaration"
  assert_absent "$mate/state/task-m.meta" "the deferred secondmate spawn published a record"
  printf 'pr=%s\n' "https://github.com/o/r/pull/8" >> "$root/state/live-a.meta"
  rc=0
  out=$(run_spawn "$case_dir" "$mate" "$case_dir/wt-m" task-m "$mate_project" --mode no-mistakes --yolo off) || rc=$?
  expect_code 0 "$rc" "the remote home's worker, or a handed-off one, took the machine's place: $out"
  pass "every local home shares one declared capacity per project origin, and remote homes do not count"
}

# A local home's state directory or task record that cannot be read could hide a
# holder, so admission refuses instead of counting without it.
test_unreadable_holders_refuse_admission() {
  local case_dir root mate out rc=0
  if [ "$(id -u)" = 0 ]; then
    printf 'ok - skipped the unreadable-holder case (root reads files regardless of mode)\n'
    return 0
  fi
  case_dir=$(make_case unreadable-holders task-c)
  root="$case_dir/home"
  mate="$case_dir/mate"
  make_home "$mate"
  printf '%s\n' schema=fm-secondmate-parent.v1 route=local "parent_home=$root" > "$mate/.fm-secondmate-parent"
  printf -- '- mate - a local mate (home: %s; scope: project work; projects: project; added 2026-09-01)\n' "$mate" \
    > "$root/data/secondmates.md"
  declare_capacity "$root" "project 2"

  write_live "$root" live-a "$case_dir/project"
  chmod 000 "$root/state/live-a.meta"
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  chmod 600 "$root/state/live-a.meta"
  expect_code 1 "$rc" "an unreadable task record did not refuse admission: $out"
  assert_contains "$out" "$root/state/live-a.meta" "the refusal did not name the unreadable task record"
  printf '%s\n' "$out" | grep -Eq 'cannot( safely)? read|cannot be read' \
    || fail "the refusal did not report a failed read"
  assert_absent "$root/state/task-c.meta" "a spawn published past an unreadable task record"

  chmod 000 "$mate/state"
  rc=0
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  chmod 755 "$mate/state"
  expect_code 1 "$rc" "an unreadable local state directory did not refuse admission: $out"
  assert_contains "$out" "$mate/state" "the refusal did not name the unreadable state directory"
  printf '%s\n' "$out" | grep -Eq 'cannot( safely)? read|cannot be read' \
    || fail "the refusal did not report a failed read"
  assert_absent "$root/state/task-c.meta" "a spawn published past an unreadable state directory"

  rc=0
  out=$(spawn_ship "$case_dir" task-c) || rc=$?
  expect_code 0 "$rc" "a readable machine did not admit the worker: $out"
  pass "an unreadable state directory or task record refuses admission rather than undercounting"
}

# Two spawns racing for the last place: the one holding the project lock
# publishes, the other cannot publish while it waits and is deferred afterwards.
test_concurrent_spawns_cannot_both_take_the_last_place() {
  local case_dir home out rc=0 hold i wt
  case_dir=$(make_case concurrent task-a task-b)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  hold="$case_dir/hold"
  wt=$(new_worktree "$case_dir" task-a)
  FM_FAKE_HOLD="$hold" spawn_ship "$case_dir" task-a "$wt" > "$case_dir/a.out" 2>&1 &
  i=0
  while [ ! -f "$hold.reached" ]; do
    i=$((i + 1))
    [ "$i" -lt 400 ] || fail "the first spawn never reached its launch: $(cat "$case_dir/a.out")"
    sleep 0.05
  done
  out=$(spawn_ship "$case_dir" task-b "$case_dir/unused") || rc=$?
  [ "$rc" -ne 0 ] || fail "a concurrent spawn launched while the last place was being taken: $out"
  assert_absent "$home/state/task-b.meta" "a concurrent spawn published past the last place"
  : > "$hold.release"
  wait || true
  assert_contains "$(cat "$case_dir/a.out")" "spawned task-a" "the lock-holding spawn did not finish"
  rc=0
  out=$(spawn_ship "$case_dir" task-b "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "the retried spawn was not deferred once the place was taken: $out"
  assert_absent "$home/state/task-b.meta" "the retried spawn published past capacity"
  pass "concurrent spawns can never both take the last place"
}

# An automatic launch waits for another allocation to finish, then proceeds
# without another watcher review when there is still capacity.
test_automatic_spawn_waits_for_allocation() {
  local case_dir home hold wt_a wt_b first i rc=0
  case_dir=$(make_case auto-wait task-a task-b)
  home="$case_dir/home"
  declare_capacity "$home" "project 3"
  hold="$case_dir/hold"
  wt_a=$(new_worktree "$case_dir" task-a)
  wt_b=$(new_worktree "$case_dir" task-b)
  FM_MODEL_CATEGORY_OVERRIDE=1 FM_FAKE_HOLD="$hold" spawn_ship "$case_dir" task-a "$wt_a" > "$case_dir/a.out" 2>&1 &
  first=$!
  for ((i=0; i<400; i++)); do
    [ ! -f "$hold.reached" ] || break
    kill -0 "$first" 2>/dev/null || break
    sleep 0.05
  done
  [ -f "$hold.reached" ] || fail "first allocation did not reach its hold: $(cat "$case_dir/a.out")"
  FM_MODEL_CATEGORY_OVERRIDE=1 FM_AUTODISPATCH=1 spawn_ship "$case_dir" task-b "$wt_b" > "$case_dir/b.out" 2>&1 || rc=$?
  [ "$rc" = 76 ] || fail "automatic contention did not defer (exit $rc): $(cat "$case_dir/b.out")"
  [ -s "$home/state/.autodispatch-lock-task-b" ] || fail "automatic contention did not record the held lock"
  : > "$hold.release"
  wait "$first" || fail "first allocation failed"
  FM_MODEL_CATEGORY_OVERRIDE=1 FM_AUTODISPATCH=1 spawn_ship "$case_dir" task-b "$wt_b" > "$case_dir/b.out" 2>&1 || fail "retry after release failed: $(cat "$case_dir/b.out")"
  assert_present "$home/state/task-b.meta" "automatic launch did not publish after release"
  pass "automatic contention records its lock and admits a retry after release"
}

test_explicit_contention_preserves_dispatch_order() (
  local case_dir home hold replay_hold first pid out id rc i
  if [ "$HAVE_TASKS_AXI" != 1 ]; then
    printf 'ok - skipped explicit dispatch replay (tasks-axi absent)\n'
    return
  fi
  case_dir=$(make_case explicit-wait task-a task-b task-c)
  home="$case_dir/home"
  export FM_CLEANUP_AUTO=0
  date +%s > "$home/state/.cleanup-low-disk"
  declare_capacity "$home" "project 2"
  tasks-axi update task-b --priority 0 --file "$home/data/backlog.md" >/dev/null || fail "set task-b's priority"
  tasks-axi update task-c --priority 1 --file "$home/data/backlog.md" >/dev/null || fail "set task-c's priority"
  hold="$case_dir/hold"
  FM_FAKE_HOLD_TICKS=2400 FM_FAKE_HOLD="$hold" spawn_ship "$case_dir" task-a > "$case_dir/a.out" 2>&1 &
  first=$!
  trap ': > "$hold.release"; wait "$first" || true' EXIT
  for ((i=0; i<2400; i++)); do
    [ ! -f "$hold.reached" ] || break
    kill -0 "$first" 2>/dev/null || break
    sleep 0.05
  done
  [ -f "$hold.reached" ] || fail "first submission never held the reservation: $(cat "$case_dir/a.out")"
  # Submit in reverse priority order while task-a owns both reservations.
  for id in task-c task-b; do
    rc=0
    out=$(spawn_ship "$case_dir" "$id" "$case_dir/unused") || rc=$?
    expect_code "$DEFER_EXIT" "$rc" "explicit contention lost $id's launch: $out"
    {
      printf '%s\n' "$case_dir/project"
      printf '%s\0' "$id" "$case_dir/project" --mode no-mistakes --yolo off --model codex-test --effort high
    } > "$case_dir/$id.before"
    cmp -s "$case_dir/$id.before" "$home/state/$id.spawn-deferred" || fail "lost $id's exact invocation"
    assert_absent "$home/state/$id.meta" "contending request published $id"
    assert_equals queued "$(row_state "$home" "$id")" "$id moved before admission"
  done
  : > "$hold.release"
  wait "$first" || fail "the original reservation was lost: $(cat "$case_dir/a.out")"
  trap - EXIT
  rc=0
  out=$(FM_AUTODISPATCH=1 spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a pending autodispatch overtook the explicit order: $out"
  assert_contains "$out" 'saved dispatch of task-c is waiting for the watcher' "autodispatch did not yield to replay"
  replay_hold="$case_dir/replay-hold"
  FM_FAKE_HOLD_TICKS=2400 FM_FAKE_REPLAY_HOLD="$replay_hold" FM_FAKE_REPLAY_META="$home/state/task-b.meta" \
    capacity_watch "$case_dir"; pid=$!
  trap ': > "$replay_hold.release"' EXIT
  for ((i=0; i<2400; i++)); do
    [ ! -f "$replay_hold.reached" ] || break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  assert_present "$replay_hold.reached" "ordered replay never reached provisional metadata: $(cat "$home/watch.out" "$home/watch.err")"
  assert_equals queued "$(row_state "$home" task-b)" "provisional metadata had already committed"
  wait_poll_cycle "$home/state" "$pid" 1200 || fail "watcher did not observe the provisional launch"
  wait_poll_cycle "$home/state" "$pid" 1200 || fail "watcher did not finish a poll with the provisional launch"
  cmp -s "$case_dir/task-b.before" "$home/state/task-b.spawn-deferred" || fail "provisional metadata retired the saved launch"
  : > "$replay_hold.release"
  trap - EXIT
  expect_capacity_wake "$home" "$pid" task-b 2400
  assert_present "$home/state/task-a.meta" "launch of task-b displaced task-a"
  assert_absent "$home/state/task-c.meta" "a lower-priority launch took the last place"
  assert_equals in_flight "$(row_state "$home" task-b)" "task-b was never committed"
  assert_equals queued "$(row_state "$home" task-c)" "a full project did not keep task-c queued"
  cmp -s "$case_dir/task-c.before" "$home/state/task-c.spawn-deferred" || fail "full capacity lost the saved launch"

  FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$case_dir/fakebin:$PATH" \
    ack_stopped_cycle "$home/state" || fail "could not acknowledge the first launch wake"
  FM_WATCH_HANDLING_SUCCESSOR=1 capacity_watch "$case_dir"; pid=$!
  for ((i=0; i<2400; i++)); do
    grep -qs '^project project admits 2 worker(s)' "$home/state/task-c.spawn-deferred.reason" && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  assert_contains "$(cat "$home/state/task-c.spawn-deferred.reason")" '2 already hold a place' \
    "native retry never recorded the full project: $(cat "$home/watch.err")"
  cmp -s "$case_dir/task-c.before" "$home/state/task-c.spawn-deferred" || fail "capacity check replaced the saved request"
  assert_absent "$home/state/task-c.meta" "retry exceeded project capacity"
  out=$(FM_ROOT_OVERRIDE='' FM_HOME="$home" FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' FM_CONFIG_OVERRIDE='' \
    FM_FAKE_CALL_LOG="$case_dir/calls.log" PATH="$case_dir/fakebin:$PATH" \
    "$TEARDOWN" task-a 2>&1) || fail "could not release task-a's capacity: $out"
  expect_capacity_wake "$home" "$pid" task-c 2400
  assert_present "$home/state/task-b.meta" "the resumed task displaced task-b"
  assert_equals in_flight "$(row_state "$home" task-c)" "task-c was never committed"
  pass "explicit contenders retain their arguments and priority, then launch with available capacity"
)

# A spawn that fails after admission removes nothing it did not create and
# leaves no record, so it holds no place afterwards.
test_failed_spawn_after_admission_holds_no_place() {
  local case_dir home out rc=0
  case_dir=$(make_case failed task-a task-b)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  printf '%s\n' '# Task' "## Captain's intent" '{TASK}' '' '## Firstmate spec' 'x' > "$home/data/task-a/brief.md"
  out=$(spawn_ship "$case_dir" task-a "$case_dir/unused") || rc=$?
  [ "$rc" -ne 0 ] && [ "$rc" -ne "$DEFER_EXIT" ] || fail "an invalid brief did not fail after admission (exit $rc): $out"
  assert_contains "$out" "still contains {TASK}" "the spawn did not fail where expected"
  assert_absent "$home/state/task-a.meta" "the failed spawn left a record"
  rc=0
  out=$(spawn_ship "$case_dir" task-b) || rc=$?
  expect_code 0 "$rc" "a failed spawn kept holding the only place: $out"
  pass "a spawn that fails after admission leaves no record and holds no place"
}

test_unreadable_declaration_refuses_every_spawn() {
  local case_dir home out rc label body before worktrees
  case_dir=$(make_case unreadable task-c)
  home="$case_dir/home"
  while IFS='|' read -r label body; do
    [ -n "$label" ] || continue
    printf '%b' "$body" > "$home/config/project-capacity"
    before=$(call_count "$case_dir")
    worktrees=$(worktree_list "$case_dir")
    rc=0
    out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
    expect_code 1 "$rc" "$label: an unreadable declaration did not refuse: $out"
    assert_contains "$out" "the project capacity declaration is unreadable" "$label: the refusal did not name the declaration"
    assert_nothing_created "$case_dir" "$home" task-c "$before" "$worktrees"
  done <<'ROWS'
missing capacity|project\n
zero capacity|project 0\n
non-numeric capacity|other-project two\n
trailing text|project 2 # suite\n
named twice|project 2\nproject 3\n
ROWS
  rm -f "$home/config/project-capacity"
  mkdir "$home/config/project-capacity"
  rc=0
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code 1 "$rc" "a declaration that is not a file did not refuse: $out"
  pass "an unreadable declaration refuses every fresh spawn rather than guessing the limit"
}

test_batch_reports_a_deferred_pair() {
  local case_dir home out rc=0
  case_dir=$(make_case batch task-c)
  home="$case_dir/home"
  declare_capacity "$home" "project 1"
  write_live "$home" live-a "$case_dir/project"
  out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" "task-c=$case_dir/project" --mode no-mistakes --yolo off) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a batch whose only pair was deferred did not exit with the deferral status: $out"
  assert_contains "$out" "batch: DEFERRED task-c ($case_dir/project) - capacity does not admit it, so it stays queued" \
    "the batch did not report the deferral"
  assert_not_contains "$out" "batch: FAILED" "the batch reported a deferral as a failure"
  pass "a batch reports a capacity deferral as deferred, not failed"
}

# A fresh pressure sample lets spawn exercise the real resource verdict without
# stressing the host or depending on the machine running the suite.
write_capacity_beat() {  # <home> <load1> <available-gb>
  cat > "$1/beat.json" <<JSON
{"schema":"lookout.beat","schema_version":"1.0","host":"fixture","interval_s":60,
 "machine":{"pressure":{"level":"ok","why":[]},"load":{"l1":$2},
 "mem":{"avail_gb":$3,"total_gb":8},"disks":[{"label":"home","free_gb":20}],"on_battery":false}}
JSON
}

# The ready-work stage publishes this reason independently of the foreground
# poll heartbeat. Wait for the new verdict while the watcher remains alive.
expect_deferred_reason() {  # <reason-file> <watcher-pid> <expected> <failure>
  local actual='' i
  for ((i=0; i<1200; i++)); do
    kill -0 "$2" 2>/dev/null || break
    { IFS= read -r actual < "$1"; } 2>/dev/null || actual=''
    [ "$actual" != "$3" ] || return 0
    sleep 0.1
  done
  fail "$4 (expected '$3', got '$actual')"
}

test_resource_verdict_defers_then_admits() {
  local case_dir home out rc before worktrees load avail reason pid reason_file
  command -v jq >/dev/null 2>&1 || { printf 'ok - skipped resource beat cases (jq absent)\n'; return; }
  case_dir=$(make_case resources task-c)
  home="$case_dir/home"
  touch "$home/config/fleet-ledger"
  printf '2\nmax-load1 12\nmin-avail-gb 2\npressure-file %s\n' "$home/beat.json" > "$home/config/lane-capacity"
  # A stale published admission must never override the current sample.
  printf '{"verdict":{"admit":true}}\n' > "$home/state/lane-capacity.json"
  before=$(call_count "$case_dir")
  worktrees=$(worktree_list "$case_dir")
  while IFS='|' read -r load avail reason; do
    write_capacity_beat "$home" "$load" "$avail"
    rc=0
    out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
    expect_code "$DEFER_EXIT" "$rc" "resource constraint did not defer: $out"
    assert_contains "$out" "$reason" "resource deferral lost its measured cause"
    assert_contains "$out" "task task-c was not launched and its backlog item stays queued" "resource deferral lost queue advice"
    assert_nothing_created "$case_dir" "$home" task-c "$before" "$worktrees"
    assert_equals "$reason" "$(cat "$home/state/task-c.spawn-deferred.reason")" "resource deferral did not record its cause for the task"
    jq -e --arg r "$reason" 'select(.event == "task.dispatch_wait" and .task == "task-c" and .value.reason == $r)' "$home/state/fleet-ledger.jsonl" >/dev/null || fail "resource deferral event lost its cause"
  done <<'ROWS'
12.28|6|load: 12.28 over its max-load1 12
0.25|2.4|memory: no room for a 0.5 GB lane (default): 2.4 GB available, 2 GB kept
ROWS
  # Half a gigabyte per lane fits once above the kept 2 GB, where 1 GB never did.
  write_capacity_beat "$home" 0.25 2.5
  rc=0
  FM_HOME="$home" bash "$ROOT/bin/fm-capacity.sh" --admit >/dev/null 2>&1 || rc=$?
  expect_code 0 "$rc" "a measured-size lane must fit in 0.5 GB above the reserve"
  write_capacity_beat "$home" 11.9 6
  rc=0
  FM_HOME="$home" bash "$ROOT/bin/fm-capacity.sh" --admit >/dev/null 2>&1 || rc=$?
  expect_code 0 "$rc" "11.9 must remain admissible to spawn"
  # Notice-only records still need the extra load margin. Keep the exact
  # invocation apart while testing that advisory path.
  cp "$home/state/task-c.spawn-deferred" "$case_dir/saved-exact-invocation"
  printf '%s\n' "$case_dir/project" > "$home/state/task-c.spawn-deferred"
  reason_file="$home/state/task-c.spawn-deferred.reason"
  capacity_watch "$case_dir"; pid=$!
  expect_deferred_reason "$reason_file" "$pid" 'load: 11.9 is less than 1 below max-load1 12' \
    "the watcher did not refresh the cause that still holds the task"
  assert_present "$home/state/task-c.spawn-deferred" "load margin lost the retry reminder"
  write_capacity_beat "$home" 0.25 2.4
  expect_deferred_reason "$reason_file" "$pid" 'memory: no room for a 0.5 GB lane (default): 2.4 GB available, 2 GB kept' \
    "the watcher did not refresh the memory cause"
  FM_HOME="$home" "$ROOT/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1
  wait "$pid" || true
  ack_stopped_cycle "$home/state" || fail "could not settle the intentional capacity test stop"
  assert_present "$home/state/task-c.spawn-deferred" "watcher stop lost the retry reminder"
  cp "$case_dir/saved-exact-invocation" "$home/state/task-c.spawn-deferred"
  before=$(call_count "$case_dir")
  worktrees=$(worktree_list "$case_dir")
  rc=0
  out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" task-c "$case_dir/project" --scout) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "a scout ignored resource admission: $out"
  assert_nothing_created "$case_dir" "$home" task-c "$before" "$worktrees"
  printf 'invalid\n' > "$home/config/lane-capacity"
  rc=0
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code 1 "$rc" "invalid lane configuration became a resource deferral: $out"
  assert_nothing_created "$case_dir" "$home" task-c "$before" "$worktrees"
  printf '2\nmax-load1 1\npressure-file %s\n' "$home/beat.json" > "$home/config/lane-capacity"
  declare_capacity "$home" 'project 1'
  write_live "$home" live-a "$case_dir/project"
  capacity_watch "$case_dir"; pid=$!
  wait_poll_cycle "$home/state" "$pid" || fail "restarted watcher did not stay quiet under load"
  write_capacity_beat "$home" 0.00 6
  wait_poll_cycle "$home/state" "$pid" || fail "free host capacity bypassed full project capacity"
  assert_present "$home/state/task-c.spawn-deferred" "full project lost the retry reminder"
  rm -f -- "$home/state/live-a.meta"
  expect_capacity_wake "$home" "$pid" task-c
  pass "fresh load and memory verdicts defer ships and scouts without effects, then admit after recovery"
}

test_saved_replay_waits_for_valid_capacity() (
  local case_dir home state id=saved-replay pin marker out rc failure pane
  local -a args
  case_dir=$(make_case saved-replay "$id")
  home="$case_dir/home"; state="$home/state"
  marker="$state/$id.spawn-deferred"
  pin=$(git -C "$case_dir/project" rev-parse HEAD)
  sed 's/mode=no-mistakes/mode=local-only/' "$home/data/$id/brief.md" > "$case_dir/brief"
  mv -- "$case_dir/brief" "$home/data/$id/brief.md"
  printf '123\nFixture pause\n%s\n' "$id" > "$state/.pause-general"
  printf '2\nmax-load1 8\npressure-file %s\n' "$home/beat.json" > "$home/config/lane-capacity"
  write_capacity_beat "$home" 9 6
  args=("$id" "$case_dir/project" --mode local-only --yolo off --local-base-commit "$pin")
  rc=0; out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" "${args[@]}") || rc=$?
  expect_code 75 "$rc" "the original native launch did not defer: $out"
  cp "$marker" "$case_dir/invocation"
  cp "$state/.pause-general" "$case_dir/pause-before"
  write_capacity_beat "$home" 7.5 6
  FM_HOME="$home" bash "$ROOT/bin/fm-capacity.sh" --admit --task-brief "$home/data/$id/brief.md" ||
    fail 'the brief never had an admissible pulse'
  if FM_HOME="$home" bash "$ROOT/bin/fm-capacity.sh" --admit-notice --task-brief "$home/data/$id/brief.md"; then
    fail 'the notice path lost its extra load margin'
  fi
  write_capacity_beat "$home" 9 6
  rc=0
  out=$(FM_AUTODISPATCH=1 FM_SPAWN_DEFERRED_RETRY=1 run_spawn "$case_dir" "$home" "$case_dir/unused" "${args[@]}") || rc=$?
  expect_code 75 "$rc" "a closed capacity pulse admitted the replay: $out"
  cmp -s "$case_dir/invocation" "$marker" || fail 'the closed pulse changed the invocation'
  assert_absent "$state/$id.meta" 'the closed pulse published a worker'
  write_capacity_beat "$home" 7.5 6

  # Exercise the native hard bound without waiting for its entire duration.
  # Other calls still run the host's runner or the supplied fixture command.
  export FM_TEST_REAL_TIMEOUT
  FM_TEST_REAL_TIMEOUT=$(type -P timeout || type -P gtimeout || true)
  cat > "$case_dir/fakebin/timeout" <<'SH'
#!/usr/bin/env bash
if [ -n "${FM_TEST_REPLAY_CAPACITY_EXIT:-}" ]; then
  for arg do
    if [[ "$arg" = */fm-capacity.sh ]]; then
      [ "$3" = 90 ] && [ -s "$FM_STATE_OVERRIDE/.task-set.lock/pid" ] || exit 1
      printf '%s\n' 'bounded capacity under task-set reservation' >> "$FM_HOME/admission-checks"
      exit "$FM_TEST_REPLAY_CAPACITY_EXIT"
    fi
  done
fi
if [ -n "$FM_TEST_REAL_TIMEOUT" ]; then exec "$FM_TEST_REAL_TIMEOUT" "$@"; fi
shift 3
exec "$@"
SH
  chmod +x "$case_dir/fakebin/timeout"
  for failure in 1 124; do
    rc=0
    out=$(FM_AUTODISPATCH=1 FM_SPAWN_DEFERRED_RETRY=1 FM_TIMEOUT_MECHANISM_OVERRIDE=timeout \
      FM_TEST_REPLAY_CAPACITY_EXIT="$failure" run_spawn "$case_dir" "$home" "$case_dir/unused" "${args[@]}") || rc=$?
    expect_code 75 "$rc" "unavailable capacity did not preserve the native replay: $out"
    assert_equals "capacity check unavailable (exit $failure)" "$(cat "$marker.reason")" 'the check result lost its cause'
    cmp -s "$case_dir/invocation" "$marker" || fail 'an unavailable check changed the saved invocation'
    assert_absent "$state/$id.meta" 'an unavailable check published a worker'
  done
  [ "$(wc -l < "$home/admission-checks")" -eq 2 ] || fail 'the check did not run under its bound and reservation'
  (
    export FM_HOME="$home" FM_STATE_OVERRIDE="$state"
    # shellcheck source=/dev/null # Lock library has its own canonical lint root.
    . "$ROOT/bin/fm-wake-lib.sh"
    lock=$(fm_task_set_lock_path "$state") || exit 1
    fm_lock_try_acquire "$lock" || exit 1
    trap 'fm_lock_release "$lock"' EXIT
    fm_lock_set_role "$lock" task-spawn || exit 1
    rc=0
    out=$(FM_AUTODISPATCH=1 FM_SPAWN_DEFERRED_RETRY=1 run_spawn "$case_dir" "$home" "$case_dir/unused" "${args[@]}") || rc=$?
    expect_code 76 "$rc" "the competing reservation did not defer the replay: $out"
  ) || fail 'fixture task-set claim failed'
  cmp -s "$case_dir/invocation" "$marker" || fail 'the competing reservation changed the invocation'

  pane=$(new_worktree "$case_dir" saved-admission)
  out=$(FM_AUTODISPATCH=1 FM_SPAWN_DEFERRED_RETRY=1 run_spawn "$case_dir" "$home" "$pane" "${args[@]}") ||
    fail "the native reservation could not use recovered capacity within the configured limit: $out"
  assert_present "$state/$id.meta" 'the successful live verdict did not publish a worker'
  [ "$(git -C "$pane" rev-parse HEAD)" = "$pin" ] || fail 'the replay lost its original pin'
  cmp -s "$case_dir/pause-before" "$state/.pause-general" || fail 'the native retry changed the pause'
  pass 'native replays preserve their invocation on error, timeout and contention and use live admission on recovery'
)

test_installation_scout_preserves_capacity_and_trust() (
  local id=installation-audit dir home state scratch store marker rc out arg
  local -a saved invocation=(--scout "$id" --installation --harness claude --model opus --effort high --herdr-resume-lock-wait)
  if [ "$HAVE_TASKS_AXI" != 1 ]; then
    printf 'ok - skipped installation scout spawn (tasks-axi absent)\n'
    return 0
  fi
  dir=$(make_case installation-audit "$id")
  home="$dir/home"
  state="$home/state"
  scratch="$home/data/$id/work"
  marker="$state/$id.spawn-deferred"
  installation_spawn() {
    FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
      FM_ROOT_OVERRIDE="$ROOT" FM_SPAWN_NO_GUARD=1 TMUX=fake,1,0 FM_BACKEND=tmux FM_DIAGNOSTICS=0 \
      HOME="$dir/user-home" CLAUDE_CONFIG_DIR="$dir/claude-config" PATH="$dir/fakebin:$PATH" \
      FM_FAKE_CALL_LOG="$dir/calls.log" FM_FAKE_PANE_PATH="$scratch" FM_TEST_CLAUDE_CALLS="$dir/claude-calls" \
      "$SPAWN" "$@"
  }
  mkdir -p "$dir/user-home" "$dir/claude-config"
  store="$dir/claude-config/.claude.json"
  printf '%s\n' '{"keep":"unrelated","projects":{"/unrelated":{"hasClaudeMdExternalIncludesApproved":false}}}' > "$store"
  cp "$store" "$dir/store-before"
  cat > "$dir/fakebin/claude" <<'CLAUDE'
#!/usr/bin/env bash
printf 'unexpected Claude call\n' >> "$FM_TEST_CLAUDE_CALLS"
exit 91
CLAUDE
  chmod +x "$dir/fakebin/claude"
  cat > "$home/config/crew-dispatch.json" <<'JSON'
{"rules":[{"category":"audit","use":{"harness":"claude","model":"opus","effort":"high"}}]}
JSON
  printf '4\nmax-load1 8\npressure-file %s\n' "$home/beat.json" > "$home/config/lane-capacity"
  cat > "$home/data/$id/brief.md" <<'BRIEF'
# Task
## Captain's intent
Inspect this installation.

## Firstmate spec
Collect read-only evidence for the task record.

This is a SCOUT task: deliver findings in the task record.
Installation audit: read-only
Dispatch category: audit
Dispatch harness: claude
Dispatch model: opus
Dispatch effort: high
BRIEF

  tasks-axi update "$id" --kind scout --file "$home/data/backlog.md" >/dev/null ||
    fail 'could not register the scout fixture'
  printf '123\nFixture pause\n%s\nincompatible-audit\n' "$id" > "$state/.pause-general"
  cp "$state/.pause-general" "$dir/pause-before"
  write_capacity_beat "$home" 9 6
  rc=0
  out=$(installation_spawn "${invocation[@]}" 2>&1) || rc=$?
  expect_code 75 "$rc" "the ordinary scout launch skipped capacity: $out"
  assert_absent "$scratch" 'a capacity refusal created the scout scratch'
  assert_absent "$state/$id.meta" 'a capacity refusal published the scout'
  cmp -s "$dir/store-before" "$store" || fail 'capacity refusal wrote trust'
  { printf '%s\n' "$scratch"; printf '%s\0' "${invocation[@]}"; } | cmp -s - "$marker" ||
    fail 'the native capacity refusal did not save the exact installation invocation'
  cp "$marker" "$dir/invocation"
  saved=()
  while IFS= read -r -d '' arg; do saved+=("$arg"); done < <(tail -n +2 "$marker")

  # A prior refusal can leave a scratch but no metadata. Preserve it until
  # the owner clears the verified empty directory before the ordinary retry.
  mkdir -m 700 "$scratch"
  write_capacity_beat "$home" 1 6
  rc=0
  out=$(installation_spawn "${saved[@]}" 2>&1) || rc=$?
  expect_code 1 "$rc" "the ordinary retry reused a retained scratch: $out"
  assert_contains "$out" 'host scratch already exists' 'the refusal lost the retained scratch cause'
  [ -d "$scratch" ] && [ -z "$(ls -A "$scratch")" ] || fail 'the retained scratch changed'
  assert_absent "$state/$id.meta" 'a retained scratch published a worker'
  cmp -s "$dir/store-before" "$store" || fail 'a retained scratch wrote trust'
  cmp -s "$dir/invocation" "$marker" || fail 'a retained scratch changed the saved arguments'
  rmdir -- "$scratch" || fail 'could not clear the verified empty fixture scratch'
  write_capacity_beat "$home" 1 6
  out=$(installation_spawn "${saved[@]}" 2>&1) || fail "the saved installation scout failed after admission: $out"
  assert_absent "$home/data/$id/host-paths" 'the scout used a host manifest'
  for arg in installation_audit=1 kind=scout harness=claude model=opus effort=high; do
    grep -Fxq -- "$arg" "$state/$id.meta" || fail "the ordinary retry lost $arg"
  done
  [ "$(grep -Ec "^new-window.* -n fm-$id( |$)" "$dir/calls.log")" -eq 1 ] ||
    fail 'expected one simulated terminal launch'
  scratch=$(CDPATH='' cd -- "$scratch" && pwd -P)
  jq -e --arg scratch "$scratch" '
    .keep == "unrelated" and .projects == {
      "/unrelated": {"hasClaudeMdExternalIncludesApproved": false},
      ($scratch): {"hasTrustDialogAccepted": true}
    }' "$store" >/dev/null || fail 'installation trust escaped the scout scratch'
  cmp -s "$dir/invocation" "$marker" || fail 'the retry changed its saved arguments'
  cmp -s "$dir/pause-before" "$state/.pause-general" || fail 'the retry changed the pause'
  assert_absent "$dir/claude-calls" 'the fixture called Claude directly'
  # Try a distinct backlog item so the successful ordinary replay above is
  # also the regression against the original host-trust classification.
  tasks-axi add incompatible-audit 'incompatible host' --kind host --file "$home/data/backlog.md" >/dev/null ||
    fail 'could not register the incompatible host kind'
  mkdir -p "$home/data/incompatible-audit"
  cp "$home/data/$id/brief.md" "$home/data/incompatible-audit/brief.md"
  cp "$store" "$dir/store-after"
  age_worker_launch "$home" 360 || fail 'could not advance the launch observation clock'
  write_capacity_beat "$home" 1 6
  rc=0
  out=$(installation_spawn incompatible-audit --scout --installation --harness claude --model opus --effort high 2>&1) || rc=$?
  expect_code 1 "$rc" "the installation flags accepted a host backlog row: $out"
  assert_contains "$out" 'requires a scout backlog item' 'the refusal lost the registered kind'
  assert_absent "$home/data/incompatible-audit/work" 'an incompatible kind created a scratch'
  assert_absent "$state/incompatible-audit.meta" 'an incompatible kind published a worker'
  cmp -s "$dir/store-after" "$store" || fail 'incompatible kind wrote trust'
  pass 'installation scout reuses its ordinary saved launch and records trust only for its scratch'
)

test_initial_permission_refusal_preserves_invocation() (
  local dir home project id=initial-permission rc=0 out
  local -a argv
  dir=$(make_case first-permission "$id")
  home="$dir/home"
  project=$(CDPATH='' cd -- "$dir/project" && pwd -P)
  printf '\nDispatch category: audit\n' >> "$home/data/$id/brief.md"
  printf '%s\n' '{"rules":[{"category":"audit","use":{"harness":"claude","model":"opus","effort":"high"}}]}' \
    > "$home/config/crew-dispatch.json"
  argv=("$id" "$project" --mode local-only --yolo off --harness codex)
  out=$(FM_AUTODISPATCH=1 run_spawn "$dir" "$home" "$dir/unused" "${argv[@]}") || rc=$?
  expect_code 1 "$rc" "the profile refusal did not stop the first launch: $out"
  assert_contains "$out" 'dispatch category, rationale or profile mismatch' 'did not reach the permission guard'
  { printf '%s\n' "$project"; printf '%s\0' "${argv[@]}" --model codex-test --effort high; } > "$dir/expected"
  cmp -s "$dir/expected" "$home/state/$id.spawn-deferred" || fail 'the first permission refusal lost the original invocation'
  grep -q "^$(printf 'permission\tprimary\tdispatch-profile-configured\t')" "$home/state/$id.dispatch-wait" ||
    fail 'initial refusal did not establish a permission wait with a configured-profile recheck'
  assert_absent "$home/state/$id.meta" 'profile refusal registered a worker'
  pass 'the first automatic permission refusal preserves the original project and argv'
)

if [ "${FM_PROJECT_CAPACITY_TEST_SAVED_RETRY_ONLY:-0}" = 1 ]; then
  test_saved_replay_waits_for_valid_capacity
  exit 0
fi

test_saved_replay_waits_for_project_inventory() (
  local case_dir home mate state id=project-replay pin marker out rc pid retry poll before worktrees pane notice
  local -a args
  if [ "$HAVE_TASKS_AXI" != 1 ]; then
    printf 'ok - skipped the native project replay case (tasks-axi absent)\n'
    return 0
  fi
  case_dir=$(make_case project-replay "$id")
  home="$case_dir/home"; state="$home/state"; mate="$case_dir/mate"
  marker="$state/$id.spawn-deferred"
  make_home "$mate"
  printf -- '- mate - a local mate (home: %s; scope: project work; projects: project; added 2026-09-01)\n' "$mate" \
    > "$home/data/secondmates.md"
  declare_capacity "$home" 'project 2'
  pin=$(git -C "$case_dir/project" rev-parse HEAD)
  git -C "$case_dir/project" branch "fm/$id" "$pin" || fail 'could not keep the task branch at its pin'
  git -C "$case_dir/project" -c commit.gpgsign=false commit --allow-empty -qm 'Advance the default independently' ||
    fail 'could not distinguish the saved task pin from the default'
  sed 's/mode=no-mistakes/mode=local-only/' "$home/data/$id/brief.md" > "$case_dir/brief"
  mv -- "$case_dir/brief" "$home/data/$id/brief.md"
  printf '123\nFixture pause\n%s\n' "$id" > "$state/.pause-general"
  printf '2\nmax-load1 8\npressure-file %s\n' "$home/beat.json" > "$home/config/lane-capacity"
  write_capacity_beat "$home" 9 6
  args=("$id" "$case_dir/project" --mode local-only --yolo off --local-base-commit "$pin")
  rc=0; out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" "${args[@]}") || rc=$?
  expect_code 75 "$rc" "the original launch did not leave a deferral: $out"
  cp "$marker" "$case_dir/invocation"
  cp "$state/$id.dispatch-wait" "$case_dir/wait-before"
  cp "$state/.pause-general" "$case_dir/pause-before"
  before=$(call_count "$case_dir")
  worktrees=$(worktree_list "$case_dir")

  # An existing but unreadable state shape fails without depending on the test's uid.
  export FM_TEST_MATE_STATE="$mate/state"
  mv -- "$mate/state" "$mate/state.readable"
  : > "$mate/state"
  write_capacity_beat "$home" 7.5 6
  rc=0
  out=$(FM_AUTODISPATCH=1 FM_SPAWN_DEFERRED_RETRY=1 run_spawn "$case_dir" "$home" "$case_dir/unused" "${args[@]}") || rc=$?
  expect_code 75 "$rc" "project inventory before acquisition did not defer the saved launch: $out"
  assert_contains "$out" "$mate/state" 'the first reserved check missed the unavailable inventory'
  cmp -s "$case_dir/invocation" "$marker" || fail 'the first reserved check changed the invocation'
  assert_nothing_created "$case_dir" "$home" "$id" "$before" "$worktrees"
  rm -f -- "$mate/state"
  mv -- "$mate/state.readable" "$mate/state"
  # Start the watcher from the original capacity wait. The direct probe
  # above recorded its own inventory failure, before the injected one.
  cp "$case_dir/wait-before" "$state/$id.dispatch-wait"
  printf 'waiting for project slot\n' > "$marker.reason"

  # Let the real watcher and the first reserved check pass. Break the inventory
  # only as the fake terminal receives the pinned worktree acquisition command.
  mv -- "$case_dir/fakebin/tmux" "$case_dir/fakebin/tmux-capacity"
  cat > "$case_dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -eu
if [[ "$*" == *'treehouse get --no-fetch'* ]] && [ ! -e "$FM_TEST_MATE_STATE.injected" ]; then
  mv -- "$FM_TEST_MATE_STATE" "$FM_TEST_MATE_STATE.readable"
  : > "$FM_TEST_MATE_STATE"
  : > "$FM_TEST_MATE_STATE.injected"
fi
exec "${BASH_SOURCE[0]%/*}/tmux-capacity" "$@"
SH
  chmod +x "$case_dir/fakebin/tmux"
  write_capacity_beat "$home" 7.5 6
  # This watcher is already handling the previous turn.
  FM_WATCH_HANDLING_SUCCESSOR=1 capacity_watch "$case_dir"; pid=$!
  for ((poll=0; poll<1500; poll++)); do
    retry=$(cat "$state/.spawn-retry.pid" 2>/dev/null || true)
    if [ -f "$mate/state.injected" ] && [ -n "$retry" ] && ! is_live_non_zombie "$retry"; then break; fi
    is_live_non_zombie "$pid" || break
    sleep 0.1
  done
  if [ "$poll" -ge 1500 ] || [ ! -f "$mate/state.injected" ] || [ ! -f "$marker" ]; then
    reap "$pid"
    fail "the post-acquisition failure lost the native replay or never reached inventory: $(cat "$home/watch.out" "$home/watch.err")"
  fi
  cmp -s "$case_dir/invocation" "$marker" || fail 'the second reserved check changed the invocation'
  assert_contains "$(cat "$marker.reason")" 'project capacity unavailable' 'the second reserved check lost its cause'
  assert_absent "$state/$id.meta" 'the failed inventory published a worker'
  [ "$(row_state "$home" "$id")" = queued ] || fail 'the failed inventory moved the backlog row'
  wait_for_exit "$pid" 1500 || fail "the watcher did not report the reserved inventory failure: $(cat "$home/watch.err")"
  out=$(cat "$state/.wake-queue")
  assert_equals 1 "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" 'the failed inventory should only announce its checked action'
  assert_contains "$out" "primary-action:$id:dispatch-internal-" 'the failure did not leave a capacity action'
  assert_contains "$out" 'Retry capacity-read-under-reservation.' 'the action did not identify the retry condition'
  FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$case_dir/fakebin:$PATH" \
    ack_stopped_cycle "$state" || fail 'could not acknowledge the reserved inventory wake'

  write_capacity_beat "$home" 7.5 6
  rm -f -- "$mate/state"
  mv -- "$mate/state.readable" "$mate/state"
  FM_WATCH_HANDLING_SUCCESSOR=1 capacity_watch "$case_dir"; pid=$!
  wait_for_exit "$pid" 1500 || fail "the watcher did not replay after inventory recovered: $(cat "$home/watch.err")"

  # Recovery may wake the primary before the replay finishes publishing its result.
  retry=$(cat "$state/.spawn-retry.pid" 2>/dev/null || true)
  for ((poll=0; poll<1200; poll++)); do
    if [ -z "$retry" ] || ! is_live_non_zombie "$retry"; then break; fi
    sleep 0.1
  done
  [ "$poll" -lt 1200 ] || fail 'the recovered replay did not finish'
  assert_present "$state/$id.meta" 'the recovered inventory did not publish a worker'
  pane=$(sed -n 's/^worktree=//p' "$state/$id.meta")
  [ "$(git -C "$pane" rev-parse HEAD)" = "$pin" ] || fail 'the recovering replay lost its original pin'
  notice="launched deferred task $id with its original dispatch"
  if ! grep -Fq "$notice" "$state/.wake-queue" 2>/dev/null; then
    assert_grep "$notice" "$state/.spawn-retry-result-$id" 'the earlier wake lost the successful retry result'
    FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" PATH="$case_dir/fakebin:$PATH" \
      ack_stopped_cycle "$state" || fail 'could not acknowledge the recovery wake'
    FM_WATCH_HANDLING_SUCCESSOR=1 capacity_watch "$case_dir"; pid=$!
    wait_for_exit "$pid" 1200 || fail "the successor did not collect the launch result: $(cat "$home/watch.err")"
  fi
  [ "$(grep -Fc "$notice" "$state/.wake-queue")" = 1 ] || fail 'expected one successful launch notice'
  assert_absent "$marker" 'the successful replay did not retire its marker'
  cmp -s "$case_dir/pause-before" "$state/.pause-general" || fail 'project recovery changed the pause'
  pass 'a failed reserved project inventory defers the exact launch until one pinned replay succeeds'
)

if [ "${FM_PROJECT_CAPACITY_TEST_INVENTORY_RETRY_ONLY:-0}" = 1 ]; then
  test_saved_replay_waits_for_project_inventory
  exit 0
fi

test_full_project_reserves_recorded_copy_before_deferring() (
  local case_dir project home state id=full-replay pin marker old_head out rc before worktrees lock
  local -a args
  case_dir=$(make_case full-replay "$id")
  project="$case_dir/project"; home="$case_dir/home"; state="$home/state"
  marker="$state/$id.spawn-deferred"
  export FM_TEST_SLOT="$case_dir/slots/1/project" FM_TEST_LEASE="$case_dir/slots/1/lease"
  mkdir -p "$case_dir/slots/1"
  git -C "$project" worktree add --quiet -b holder "$FM_TEST_SLOT" || fail 'could not create registered slot'
  printf '{"worktrees":[{"name":"1","path":"%s"}]}\n' "$FM_TEST_SLOT" > "$case_dir/slots/treehouse-state.json"
  old_head=$(git -C "$FM_TEST_SLOT" rev-parse HEAD)
  printf '%s\n' 'Uncommitted work in the registered copy' > "$case_dir/old-draft"
  cp "$case_dir/old-draft" "$FM_TEST_SLOT/draft.txt"
  write_live "$home" incumbent "$project" "worktree=$FM_TEST_SLOT"
  declare_capacity "$home" 'project 1'

  pin=$(git -C "$project" rev-parse HEAD)
  git -C "$project" branch "fm/$id" "$pin" || fail 'could not keep the queued task at its pin'
  git -C "$project" -c commit.gpgsign=false commit --allow-empty -qm 'Advance the default independently' ||
    fail 'could not distinguish the queued pin from the default'
  sed 's/mode=no-mistakes/mode=local-only/' "$home/data/$id/brief.md" > "$case_dir/brief"
  mv -- "$case_dir/brief" "$home/data/$id/brief.md"
  printf '2\nmax-load1 8\npressure-file %s\n' "$home/beat.json" > "$home/config/lane-capacity"
  write_capacity_beat "$home" 9 6
  args=("$id" "$project" --mode local-only --yolo off --local-base-commit "$pin")
  rc=0; out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" "${args[@]}") || rc=$?
  expect_code 75 "$rc" "the original pinned order was not deferred: $out"
  cp "$marker" "$case_dir/invocation"

  lock=$(FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_treehouse_project_lock_path "$2"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$project") || fail 'could not identify the project reservation'
  export FM_TEST_PROJECT_LOCK="$lock"
  cat > "$case_dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
set -eu
case "${1:-}:${2:-}" in
  lease:--help) printf '%s\n' '--lease-holder' ;;
  status:--help) printf '%s\n' '--json' ;;
  status:--json)
    jq -nc --arg path "$FM_TEST_SLOT" '[{name:"1",path:$path,lease_id:""}]' ;;
  lease:1)
    [ "${3:-}" = --lease-holder ] && [ "${4:-}" = firstmate:incumbent ] && [ ! -e "$FM_TEST_LEASE" ] || exit 1
    kill -0 "$(cat "$FM_TEST_PROJECT_LOCK/pid")" || exit 1
    printf '%s\n' "$4" > "$FM_TEST_LEASE"
    printf '%s\n' "$FM_TEST_SLOT" ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$case_dir/fakebin/treehouse"
  before=$(call_count "$case_dir"); worktrees=$(worktree_list "$case_dir")
  write_capacity_beat "$home" 7.5 6
  rc=0
  out=$(FM_AUTODISPATCH=1 FM_SPAWN_DEFERRED_RETRY=1 run_spawn "$case_dir" "$home" "$case_dir/unused" "${args[@]}") || rc=$?
  expect_code 75 "$rc" "a full project did not defer the saved order: $out"
  assert_contains "$out" 'incumbent' 'the replay did not observe the occupied project place'
  assert_present "$FM_TEST_LEASE" 'full capacity deferred the replay before reserving the existing copy'
  assert_equals firstmate:incumbent "$(cat "$FM_TEST_LEASE")" 'the reservation changed the existing owner'
  cmp -s "$case_dir/invocation" "$marker" || fail 'the full project changed the saved argv or pin'
  cmp -s "$case_dir/old-draft" "$FM_TEST_SLOT/draft.txt" || fail 'the registered copy lost its uncommitted work'
  [ "$(git -C "$FM_TEST_SLOT" rev-parse HEAD)" = "$old_head" ] || fail 'the registered copy lost its head'
  assert_nothing_created "$case_dir" "$home" "$id" "$before" "$worktrees"
  pass 'a full project protects the registered copy under reservation and preserves the pinned replay'
)

if [ "${FM_PROJECT_CAPACITY_TEST_FULL_LEASE_ONLY:-0}" = 1 ]; then
  test_full_project_reserves_recorded_copy_before_deferring
  exit 0
fi

test_sustained_load_defers_only_heavy_work() {
  local case_dir home fakebin out rc=0 pid
  command -v jq >/dev/null 2>&1 && [ "$HAVE_TASKS_AXI" = 1 ] ||
    { printf 'ok - skipped sustained load queue case (jq or tasks-axi absent)\n'; return; }
  case_dir=$(make_case sustained-load task-c task-light)
  home="$case_dir/home"
  fakebin="$case_dir/fakebin"
  # Use the portable sysctl path so the test controls both load windows.
  cat > "$fakebin/uname" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in -s) echo Darwin ;; *) exec /usr/bin/uname "$@" ;; esac
SH
  cat > "$fakebin/getconf" <<'SH'
#!/usr/bin/env bash
[ "$1" = _NPROCESSORS_ONLN ] && echo 4
SH
  cat > "$fakebin/sysctl" <<'SH'
#!/usr/bin/env bash
[ "$2" = vm.loadavg ] && cat "${0%/*}/loadavg"
SH
  chmod +x "$fakebin/uname" "$fakebin/getconf" "$fakebin/sysctl"
  printf '3.54 17.16 2.00\n' > "$fakebin/loadavg"
  printf '3\nmax-load1 40\nmax-load5-per-core 4\npressure-file %s\n' "$home/beat.json" > "$home/config/lane-capacity"
  printf 'Dispatch CPU: heavy\n' >> "$home/data/task-c/brief.md"
  write_capacity_beat "$home" 3.54 4.4
  out=$(spawn_ship "$case_dir" task-c "$case_dir/unused") || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "heavy work was not deferred under sustained load: $out"
  assert_contains "$out" 'sustained load 17.16' "the heavy task must be gated by the five-minute load"
  assert_equals queued "$(row_state "$home" task-c)" "the heavy task must stay queued"
  out=$(spawn_ship "$case_dir" task-light) || fail "model work did not launch under sustained load: $out"
  assert_present "$home/state/task-light.meta" "the model worker did not publish its launch record"
  capacity_watch "$case_dir"; pid=$!
  wait_poll_cycle "$home/state" "$pid" || fail "the watcher did not hold the heavy task while load remained high"
  assert_equals queued "$(row_state "$home" task-c)" "retry bypassed the sustained load check"
  age_worker_launch "$home" 360 || fail "could not advance the launch clock"
  printf '3.54 15.95 2.00\n' > "$fakebin/loadavg"
  expect_capacity_wake "$home" "$pid" task-c
  pass "sustained load defers only the heavy task and its retry starts it after load falls"
}

test_batch_rereads_lane_capacity_after_each_spawn() {
  local case_dir home out rc=0 wt
  command -v jq >/dev/null 2>&1 || { printf 'ok - skipped resource batch case (jq absent)\n'; return; }
  case_dir=$(make_case resource-batch task-a task-b)
  home="$case_dir/home"
  printf '1\npressure-file %s\n' "$home/beat.json" > "$home/config/lane-capacity"
  write_capacity_beat "$home" 0.25 6
  wt=$(new_worktree "$case_dir" task-a)
  out=$(run_spawn "$case_dir" "$home" "$wt" "task-a=$case_dir/project" "task-b=$case_dir/project" --mode no-mistakes --yolo off) || rc=$?
  expect_code "$DEFER_EXIT" "$rc" "batch did not reread capacity after its first launch: $out"
  assert_present "$home/state/task-a.meta" "batch did not publish its admitted first worker"
  assert_contains "$out" "full: 1 of 1 lanes" "batch ignored the preceding worker's record"
  assert_contains "$out" "batch: DEFERRED task-b" "batch mislabeled a resource deferral"
  assert_not_contains "$out" "batch: FAILED" "batch reported resource deferral as failure"
  assert_absent "$home/state/task-b.meta" "batch published a second worker beyond the ceiling"
  assert_absent "$home/data/task-b/launch-brief.md" "batch rendered a deferred worker's brief"
  if [ "$HAVE_TASKS_AXI" = 1 ]; then
    assert_equals in_flight "$(row_state "$home" task-a)" "first worker did not start"
    assert_equals queued "$(row_state "$home" task-b)" "second worker did not stay queued"
  fi
  pass "batch publishes one worker before rereading live capacity for the next"
}

age_worker_launch() {  # <home> <seconds-ago>
  python3 - "$1/state/.last-lane-launch" "$2" <<'PY'
import os
import sys
import time
stamp = time.time() - int(sys.argv[2])
os.utime(sys.argv[1], (stamp, stamp))
PY
}

if [ "${FM_PROJECT_CAPACITY_CASE:-}" = installation-trust ]; then
  test_installation_scout_preserves_capacity_and_trust
  exit $?
fi
# A deferral outlives the matrix its profile came from. The replay takes the
# profile the brief's category lists now, unless the order bypassed the matrix.
test_saved_replay_follows_a_changed_dispatch_matrix() (
  local case_dir home id pane marker out rc arg
  local -a saved
  if [ "$HAVE_TASKS_AXI" != 1 ] || ! command -v jq >/dev/null 2>&1; then
    printf 'ok - skipped the changed matrix replay case (jq or tasks-axi absent)\n'
    return 0
  fi
  matrix() {  # <harness> <model> <effort> [extra rule fields]
    printf '{"rules":[{"category":"work",%s"use":{"harness":"%s","model":"%s","effort":"%s"}}]}\n' \
      "${4:-}" "$1" "$2" "$3" > "$home/config/crew-dispatch.json"
  }
  defer() {  # <case name> <task>; saves a claude dispatch behind a full project
    id=$2
    case_dir=$(make_case "$1" "$id")
    home="$case_dir/home"; marker="$home/state/$id.spawn-deferred"
    fm_fake_exit0 "$case_dir/fakebin" quota-axi
    printf '\nDispatch category: work\n' >> "$home/data/$id/brief.md"
    matrix claude codex-test high
    declare_capacity "$home" 'project 1'
    write_live "$home" incumbent "$case_dir/project"
    rc=0
    out=$(run_spawn "$case_dir" "$home" "$case_dir/unused" "$id" "$case_dir/project" \
      --mode no-mistakes --yolo off --harness claude) || rc=$?
    expect_code "$DEFER_EXIT" "$rc" "the original launch did not defer: $out"
    rm -f -- "$home/state/incumbent.meta"
    saved=()
    while IFS= read -r -d '' arg; do saved+=("$arg"); done < <(tail -n +2 "$marker")
    pane=$(new_worktree "$case_dir" "$id")
  }
  replay() {  # run_spawn appends the model and effort the saved order ends with
    rc=0
    out=$(FM_AUTODISPATCH=1 FM_SPAWN_DEFERRED_RETRY=1 run_spawn "$case_dir" "$home" "$pane" \
      "${saved[@]:0:${#saved[@]}-4}") || rc=$?
  }

  defer matrix-changed task-moved
  matrix codex codex-next medium
  replay
  expect_code 0 "$rc" "the replay did not follow the changed matrix: $out"
  assert_contains "$out" 'no longer lists claude codex-test high; launching with codex codex-next medium' \
    'the replay replaced the saved profile without saying so'
  assert_grep 'harness=codex' "$home/state/$id.meta" 'the worker kept the stale harness'
  assert_grep 'model=codex-next' "$home/state/$id.meta" 'the worker kept the stale model'
  assert_grep 'effort=medium' "$home/state/$id.meta" 'the worker kept the stale effort'

  defer matrix-approval task-approval
  matrix codex codex-next medium '"approval":"captain",'
  cp "$marker" "$case_dir/invocation"
  replay
  expect_code 1 "$rc" "the replay selected a profile that needs the captain: $out"
  assert_contains "$out" 'dispatch category, rationale or profile mismatch' 'the refusal lost its cause'
  assert_absent "$home/state/$id.meta" 'an unapproved profile launched'
  cmp -s "$case_dir/invocation" "$marker" || fail 'the refusal changed the saved order'

  # An explicit choice stays as ordered, however the matrix reads at replay.
  export FM_MODEL_CATEGORY_OVERRIDE=1
  defer matrix-bypassed task-chosen
  unset FM_MODEL_CATEGORY_OVERRIDE
  assert_equals --category-override "${saved[${#saved[@]}-1]}" 'the deferral dropped the explicit matrix bypass'
  matrix codex codex-next medium
  rc=0
  out=$(FM_AUTODISPATCH=1 FM_SPAWN_DEFERRED_RETRY=1 FM_HOME="$home" FM_ROOT_OVERRIDE='' \
    FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' FM_PROJECTS_OVERRIDE='' FM_CONFIG_OVERRIDE='' \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" FM_BACKEND=tmux FM_FAKE_PANE_PATH="$pane" \
    FM_FAKE_CALL_LOG="$case_dir/calls.log" PATH="$case_dir/fakebin:$PATH" "$SPAWN" "${saved[@]}" 2>&1) || rc=$?
  assert_not_contains "$out" 're-resolved the saved dispatch' 'the matrix overrode an explicit choice'
  assert_not_contains "$out" 'profile mismatch' 'the replay lost the explicit bypass'
  pass 'a saved dispatch follows a changed matrix and keeps an explicit bypass'
)

if [ "${FM_PROJECT_CAPACITY_CASE:-}" = replay-matrix ]; then
  test_saved_replay_follows_a_changed_dispatch_matrix
  exit $?
fi

if [ "${FM_PROJECT_CAPACITY_CASE:-}" = initial-permission ]; then
  test_initial_permission_refusal_preserves_invocation
  exit $?
fi

if [ "${FM_PROJECT_CAPACITY_CASE:-}" = resource-verdict ]; then
  test_resource_verdict_defers_then_admits
  exit $?
fi

test_recent_launch_spaces_a_dispatch_burst() {
  local case_dir home out rc id FM_TEST_LOCK_DIR
  command -v jq >/dev/null 2>&1 || { printf 'ok - skipped launch pacing case (jq absent)\n'; return; }
  case_dir=$(make_case launch-burst task-a task-b task-c task-d)
  home="$case_dir/home"
  export FM_TEST_LOCK_DIR="$case_dir/test-slots"
  mkdir -p "$FM_TEST_LOCK_DIR"
  printf '12\nmax-load1 40\npressure-file %s\n' "$home/beat.json" > "$home/config/lane-capacity"
  write_capacity_beat "$home" 17 6
  out=$(spawn_ship "$case_dir" task-a) || fail "first worker should launch: $out"
  assert_present "$home/state/task-a.meta" "first launch must publish its worker"
  assert_present "$home/state/.last-lane-launch" "first launch must publish its submission time"
  for id in task-b task-c task-d; do
    # Each request belongs to the same simulated minute, even on a busy host.
    age_worker_launch "$home" 0 || fail "could not set the launch clock"
    rc=0
    out=$(spawn_ship "$case_dir" "$id") || rc=$?
    expect_code "$DEFER_EXIT" "$rc" "launch burst admitted a second worker at unchanged load: $out"
    assert_contains "$out" 'observing load after a recent worker start' "deferral must explain the wait"
    assert_present "$home/state/$id.spawn-deferred" "the deferred worker lost its retry"
    assert_absent "$home/state/$id.meta" "a deferred worker published a launch record"
    assert_absent "$home/data/$id/launch-brief.md" "a deferred worker rendered its launch"
  done
  age_worker_launch "$home" 360 || fail "could not advance the launch clock"
  write_capacity_beat "$home" 38 6
  out=$(spawn_ship "$case_dir" task-b "$case_dir/wt-task-b") || fail "next worker should launch after sampling load: $out"
  assert_present "$home/state/task-b.meta" "admission did not reopen after its observation window"
  pass "four requests start one worker at a time and a deferred request can then launch"
}

if [ "${FM_PROJECT_CAPACITY_TEST_PAUSE_ORDER:-0}" = 1 ]; then
  test_order_during_pause_uses_normal_capacity
  exit 0
fi

if [ "${FM_PROJECT_CAPACITY_TEST_AUTO_WAIT:-0}" = 1 ]; then
  test_automatic_spawn_waits_for_allocation
  exit 0
fi

if [ "${FM_PROJECT_CAPACITY_TEST_EXPLICIT_WAIT:-0}" = 1 ]; then
  test_explicit_contention_preserves_dispatch_order
  exit 0
fi

if [ "${FM_PROJECT_CAPACITY_TEST_EVENTS:-0}" != 0 ]; then
  test_dispatch_wait_events
  exit 0
fi

test_order_during_pause_uses_normal_capacity
test_recent_launch_spaces_a_dispatch_burst
test_dispatch_wait_events
test_resource_verdict_defers_then_admits
test_saved_replay_waits_for_valid_capacity
test_saved_replay_waits_for_project_inventory
test_full_project_reserves_recorded_copy_before_deferring
test_sustained_load_defers_only_heavy_work
test_batch_rereads_lane_capacity_after_each_spawn
test_undeclared_capacity_keeps_dispatch_uncapped
test_default_load_defers_and_recovers
test_available_capacity_admits_the_worker
test_exhausted_capacity_defers_without_leaving_anything_behind
test_installation_scout_preserves_capacity_and_trust
test_initial_permission_refusal_preserves_invocation
test_saved_replay_follows_a_changed_dispatch_matrix
test_spaced_project_name_is_declared
test_hash_prefixed_project_name_is_declared
test_symlinked_home_counts_each_worker_once
test_release_frees_a_place
test_restart_does_not_count_its_own_record
test_occupancy_counts_only_this_projects_workers
test_capacity_is_shared_by_every_local_home
test_unreadable_holders_refuse_admission
test_concurrent_spawns_cannot_both_take_the_last_place
test_automatic_spawn_waits_for_allocation
test_explicit_contention_preserves_dispatch_order
test_failed_spawn_after_admission_holds_no_place
test_unreadable_declaration_refuses_every_spawn
test_batch_reports_a_deferred_pair
