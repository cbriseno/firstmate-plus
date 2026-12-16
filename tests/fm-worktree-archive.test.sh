#!/usr/bin/env bash
# Native dispatch, archived worktree custody and resume in a disposable pool.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
for tool in treehouse tmux jq; do
  command -v "$tool" >/dev/null || { printf 'skip: %s is required for the isolated pool\n' "$tool"; exit 0; }
done

tmp=$(fm_test_tmproot fm-worktree-archive)

test_archive_close_guard() {
  local home="$tmp/guard-home" project="$tmp/guard project" copy="$tmp/pool/slot/checkout"
  local -x HOME="$tmp/user" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data"
  local -x FM_CONFIG_OVERRIDE="$home/config" FM_TIMEOUT_GRACE=1
  mkdir -p "$home/state" "$home/config" "$home/data" "$home/tools" "$HOME" "$tmp/pool/slot"
  fm_git_worktree "$project" "$copy" fixture
  printf '{}\n' > "$tmp/pool/treehouse-state.json"
  printf 'unsaved work\n' > "$copy/local"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '# Backlog\n' > "$home/data/backlog.md"
  printf 'kind=ship\nproject=%s\nworktree=%s\nmode=local-only\nspawn_gen=g1\n' "$project" "$copy" > "$home/state/held.meta"
  printf 'park_phase=parked\nspawn_gen=g1\n' > "$home/state/held.parked"
  cp "$home/state/held.meta" "$home/expected"
  local -x FM_ARCHIVE_REAL_BASH FM_ARCHIVE_PROJECT="$project"
  FM_ARCHIVE_REAL_BASH=$(command -v bash)
  cat > "$home/tools/bash" <<'SH'
#!/bin/bash
case "$1:$2" in
  */fm-teardown.sh:busy)
    exec python3 - "$FM_HOME" <<'PY'
from pathlib import Path
import sys, time
home = Path(sys.argv[1])
(home / "held").touch()
while not (home / "release").exists():
    time.sleep(.1)
PY
    ;;
  */fm-teardown.sh:held)
    [ "$#:$3:$4:$5:$7" = "8:--preserve:--legacy-record:--preserve-if:g1" ] &&
      [ "$8" = "$FM_ARCHIVE_PROJECT" ] || exit 2
    echo "$6" >> "$FM_HOME/attempts"
    if [ -f "$FM_HOME/checked-refusal" ] && [ "$6" = reconcile ]; then
      [ "${FM_ARCHIVE_CLASSIFY_REFUSAL:-0}" = 1 ] || exit 75
      exit 79
    fi
    [ ! -e "$FM_HOME/succeed" ] || exit 4
    trap '' TERM HUP
    echo "$$" > "$FM_HOME/closing"
    /bin/sleep 25 & echo "$!" > "$FM_HOME/leaf"
    wait
    exit 1 ;;
  */fm-worktree-archive.sh:sweep)
    touch "$FM_HOME/fallback"
    exit 75 ;;
esac
exec "$FM_ARCHIVE_REAL_BASH" "$@"
SH
  chmod +x "$home/tools/bash"
  local -x PATH="$home/tools:$PATH"
  if [ "${FM_TEST_ONLY:-}" = archive_inbox ] || [ -z "${FM_TEST_ONLY:-}" ]; then
    exercise_inbox_refusal "$home" "$copy"
    [ "${FM_TEST_ONLY:-}" != archive_inbox ] || return 0
  fi
  exercise_archive_close_guard "$home" "$project" "$copy"
}

exercise_inbox_refusal() (
  local home=$1 copy=$2 inbox="$1/state/held.inbox" out
  local receipt="$1/state/worktree-archive-refused-reconcile/held"
  mkdir -p "$inbox/handled" "${receipt%/*}"
  printf 'unread fixture order\n' > "$inbox/001.msg"
  touch "$home/succeed"
  # A generic negative record from an older installation cannot hide a
  # concrete blocker. A handled message must not wait for its TTL either.
  printf '%s\nservices\nautomatic preserving close refused the task\n\n' "$(date +%s)" > "$receipt"
  out=$("$FM_ARCHIVE_REAL_BASH" "$ROOT/bin/fm-worktree-archive.sh" maintain 2>&1) ||
    fail 'unread steering broke archive maintenance'
  assert_contains "$out" 'unread steering requires disposition' 'a generic refusal hid unread steering'
  assert_grep 'unread steering requires disposition' "$receipt" 'the reason was not retained'
  assert_absent "$home/attempts" 'unread steering reached teardown'
  assert_equals 'unread fixture order' "$(cat "$inbox/001.msg")" 'maintenance consumed an unread order'
  assert_equals 'unsaved work' "$(cat "$copy/local")" 'maintenance lost the working copy'
  mv "$inbox/001.msg" "$inbox/handled/"
  # Simulate coarse timestamps where the inbox did not become visibly newer.
  touch -r "$receipt" "$inbox"
  "$FM_ARCHIVE_REAL_BASH" "$ROOT/bin/fm-worktree-archive.sh" maintain >/dev/null 2>&1 ||
    fail 'acknowledged steering blocked maintenance'
  assert_equals 'reconcile' "$(cat "$home/attempts")" 'acknowledgement did not release exactly one retry'
  assert_present "$inbox/handled/001.msg" 'the handled receipt disappeared'
  rm -f -- "$home/attempts" "$home/succeed" "$home/fallback" "$receipt"
  pass 'reconciliation preserves unread orders and retires their refusal as soon as they are handled'
)

exercise_archive_close_guard() (
  local home=$1 project=$2 copy=$3
  local actor supervisor='' owner='' rc i pid file mode guard_state="$FM_STATE_OVERRIDE"
  # shellcheck source=/dev/null
  . "$ROOT/bin/fm-wake-lib.sh"
  fm_current_pid actor || fail 'cannot identify the test owner'
  mkdir "$guard_state/.watch.lock" "$guard_state/.watch-worker-completion.lock"
  printf '%s\n' "$actor" > "$guard_state/.watch.lock/pid"
  printf '%s\n' "$actor" > "$guard_state/.watch-worker-completion.lock/pid"
  trap 'touch "$home/release"; if [ -n "$supervisor" ]; then wait "$supervisor" 2>/dev/null || :; fi' EXIT
  python3 -B "$ROOT/bin/fm-watch-close.py" "$actor" "$actor" 90 1 busy --watcher-close "$actor" unused g1 &
  supervisor=$!
  for ((i=0; i<160; i++)); do [ ! -e "$home/held" ] || break; sleep .05; done
  [ -e "$home/held" ] || fail 'worker close did not acquire the guard'
  : > "$home/succeed"
  rc=0
  "$FM_ARCHIVE_REAL_BASH" "$ROOT/bin/fm-worktree-archive.sh" maintain > "$home/out" 2>&1 || rc=$?
  if [ "$rc" != 75 ] || [ -e "$home/attempts" ] || [ -e "$home/fallback" ] ||
    [ -e "$guard_state/worktree-archive-refused-reconcile/held" ] || ! kill -0 "$supervisor"; then
    fail "maintenance competed with an active close or treated contention as a refusal: $rc $(cat "$home/out")"
  fi
  touch "$home/release"
  wait "$supervisor" || fail 'the live worker close was interrupted'
  supervisor=
  printf '%s\n' "$actor" > "$guard_state/.watch-worker-completion.waiting"
  rc=0
  FM_ARCHIVE_WATCH_PID="$actor" "$FM_ARCHIVE_REAL_BASH" "$ROOT/bin/fm-worktree-archive.sh" maintain > "$home/out" 2>&1 || rc=$?
  [ "$rc" = 75 ] && [ ! -e "$home/attempts" ] && [ ! -e "$home/fallback" ] ||
    fail 'background reconciliation overtook a waiting completion pass'
  printf '99999999\n' > "$guard_state/.watch-worker-completion.waiting"
  rc=0
  FM_ARCHIVE_WATCH_PID=99999999 "$FM_ARCHIVE_REAL_BASH" "$ROOT/bin/fm-worktree-archive.sh" reclaim "$project" incoming || rc=$?
  [ "$rc" = 75 ] && [ ! -e "$home/attempts" ] || fail 'a replaced watcher started another preserving close'
  rm "$home/succeed"
  for mode in maintain reclaim; do
    rm -f "$home/leaf" "$home/closing" "$guard_state/.watch-worker-close.interrupted"
    if [ "$mode" = maintain ]; then
      FM_WORKER_CLOSE_TIMEOUT_SECS=60 "$FM_ARCHIVE_REAL_BASH" "$ROOT/bin/fm-worktree-archive.sh" maintain > "$home/out" 2>&1 &
    else
      FM_WORKER_CLOSE_TIMEOUT_SECS=2 "$FM_ARCHIVE_REAL_BASH" "$ROOT/bin/fm-worktree-archive.sh" reclaim "$project" incoming > "$home/out" 2>&1 &
    fi
    owner=$!
    for ((i=0; i<450; i++)); do [ ! -s "$home/leaf" ] || break; sleep .1; done
    [ -s "$home/leaf" ] || fail "$mode never entered teardown: $(cat "$home/out")"
    rc=0
    python3 -B "$ROOT/bin/fm-watch-close.py" --available || rc=$?
    [ "$rc" = 75 ] || fail 'worker completion could overlap the archive close'
    if [ "$mode" = maintain ]; then kill -KILL "$owner"; wait "$owner" 2>/dev/null || :; fi
    for file in leaf closing; do
      read -r pid < "$home/$file"
      for ((i=0; i<180; i++)); do fm_pid_alive "$pid" || break; sleep .05; done
      ! fm_pid_alive "$pid" || fail "$mode left a close process running"
    done
    if [ "$mode" = reclaim ]; then
      rc=0; wait "$owner" || rc=$?
      [ "$rc" = 75 ] || fail "interrupted reclaim did not defer: $rc"
    fi
    [ -s "$guard_state/.watch-worker-close.interrupted" ] && [ ! -e "$home/fallback" ] &&
      [ ! -e "$guard_state/worktree-archive-refused-reconcile/held" ] &&
      cmp -s "$guard_state/held.meta" "$home/expected" && [ "$(cat "$copy/local")" = 'unsaved work' ] ||
      fail "$mode lost evidence or continued after an interrupted close"
  done
  touch "$home/succeed"
  "$FM_ARCHIVE_REAL_BASH" "$ROOT/bin/fm-worktree-archive.sh" reclaim "$project" incoming ||
    fail 'a later preserving close did not accept exit 4'
  assert_equals $'reconcile\nparked\nparked' "$(cat "$home/attempts")" 'a preserving close was duplicated or skipped'
  pass 'archive closes share worker exclusion and stop on owner loss or timeout without handing work to a fallback'
  touch "$home/checked-refusal"
  : > "$home/attempts"
  for mode in first repeat; do
    "$FM_ARCHIVE_REAL_BASH" "$ROOT/bin/fm-worktree-archive.sh" maintain > "$home/out" 2>&1 ||
      fail "checked refusal broke $mode maintenance: $(cat "$home/out")"
  done
  assert_equals 'reconcile' "$(cat "$home/attempts")" 'unchanged validation re-ran teardown'
  [ -s "$guard_state/worktree-archive-refused-reconcile/held" ] || fail 'missing validation receipt'
  FM_WORKTREE_ARCHIVE_REFUSED_RECHECK=0 "$FM_ARCHIVE_REAL_BASH" "$ROOT/bin/fm-worktree-archive.sh" maintain \
    > "$home/out" 2>&1 || fail 'expired receipt blocked maintenance'
  assert_equals $'reconcile\nreconcile' "$(cat "$home/attempts")" 'expired refusal did not recheck'
  cmp -s "$guard_state/held.meta" "$home/expected" || fail 'negative evidence changed task custody'
  pass 'a completed refusal avoids unchanged reconciliation until expiry without caching busy guards'
)

test_archive_job_history() (
  local jobs="$tmp/archive jobs" record i verdict
  SCRIPT_DIR="$ROOT/bin"
  # shellcheck source=bin/fm-worktree-archive-lib.sh
  . "$SCRIPT_DIR/fm-worktree-archive-lib.sh"
  fm_archive_jobs_settled "$jobs" || fail 'a task without jobs cannot close'
  mkdir "$jobs" || exit 1
  fm_archive_jobs_settled "$jobs" || fail 'empty job directory was treated as running'
  for ((i=0; i<155; i++)); do
    printf '{"state":"done"}\n' > "$jobs/$i.json"
  done
  printf '{"state":"failed"}\n' > "$jobs/failed.json"
  printf '{"state":"pending"}\n' > "$jobs/.upload.tmp"
  fm_archive_jobs_settled "$jobs" || fail 'a finished job history prevented release'
  record="$jobs/last.json"
  for verdict in pending starting running stopping stopped unknown; do
    printf '{"state":"%s"}\n' "$verdict" > "$record"
    if fm_archive_jobs_settled "$jobs"; then fail "released a job in $verdict"; fi
  done
  for verdict in '' '[]' '{}' '{"state":"done"' '{"state":"running"}{"state":"done"}'; do
    printf '%s\n' "$verdict" > "$record"
    if fm_archive_jobs_settled "$jobs"; then fail 'accepted a malformed job record'; fi
  done
  rm "$record"
  ln -s "$jobs/1.json" "$record"
  if fm_archive_jobs_settled "$jobs"; then fail 'followed a linked job'; fi
  rm "$jobs/1.json"
  if fm_archive_jobs_settled "$jobs"; then fail 'ignored a dangling job link'; fi
  rm "$record"
  mkdir "$record"
  if fm_archive_jobs_settled "$jobs"; then fail 'ignored a non-file job record'; fi
  rmdir "$record"
  ln -s "$jobs" "$tmp/linked"
  if fm_archive_jobs_settled "$tmp/linked"; then fail 'followed a linked job inventory'; fi
  fm_archive_jobs_settled "$jobs" || fail 'a completed job history never recovered'
  pass 'archive custody rechecks the complete job history and rejects nonterminal or unreadable entries'
)

case "${FM_TEST_ONLY:-}" in
  archive_close_guard|archive_inbox) test_archive_close_guard; exit $? ;;
  archive_job_history) test_archive_job_history; exit $? ;;
  '') test_archive_job_history && test_archive_close_guard || exit 1 ;;
esac

# A rejected copy must cost no Git operations until a retry is due.
test_refused_copy_scan() (
  local home=$tmp/scan copy=$tmp/scan/copy trace=$tmp/scan/trace rc
  export FM_HOME="$home"
  mkdir -p "$home/state/worktree-archive-refused" "$home/data/review"
  git init -q "$copy" || fail 'cannot create a copy for the scan'
  git -C "$copy" read-tree --empty || fail 'cannot create a fresh index'
  printf 'kind=ship\nworktree=%s\n' "$copy" > "$home/state/review.meta"
  touch -t 202001010000 "$home/state/review.meta" "$home/state/review.parked"
  date +%s > "$home/state/worktree-archive-refused/review"
  printf "services\n" >> "$home/state/worktree-archive-refused/review"
  sweep() {
    rc=0
    : > "$trace"
    HOME="$home" GIT_TRACE="$trace" bash "$ROOT/bin/fm-worktree-archive.sh" sweep || rc=$?
    expect_code 75 "$rc" 'a scan cannot archive the fresh copy'
  }
  sweep
  ! grep -q 'ls-files' "$trace" || fail 'a sweep scanned an unchanged rejected copy'
  local services=$home/state/.post-install-continuations head
  head=$(git -C "$copy" hash-object --stdin </dev/null)
  mkdir -p "$services"
  touch "$services/other-$head.unverified"
  touch -t 203001010000 "$services"
  sweep
  ! grep -q 'ls-files' "$trace" || fail 'an unrelated installation reopened the refusal'
  touch "$services/review-$head.unverified"
  sweep
  assert_grep 'ls-files' "$trace" 'a pending verification did not reopen its own refusal'
  rm -- "$services/review-$head.unverified"
  date +%s > "$home/state/worktree-archive-refused/review"
  printf 'services %s\n' "$head" >> "$home/state/worktree-archive-refused/review"
  sweep
  assert_grep 'ls-files' "$trace" 'a cleared verification did not reopen its own refusal'
  date +%s > "$home/state/worktree-archive-refused/review"
  printf "services\n" >> "$home/state/worktree-archive-refused/review"
  FM_WORKTREE_ARCHIVE_REFUSED_RECHECK=0 sweep
  assert_grep 'ls-files' "$trace" 'a sweep skipped an expired refusal'
  touch -t 203001010000 "$home/data/review"
  sweep
  assert_grep 'ls-files' "$trace" 'a sweep skipped a changed refusal'
  pass 'an unchanged refusal skips Git until a retry is due'
)
test_refused_copy_scan || exit 1

LAB_HOME_HELPER="$ROOT/bin/fm-lab-home.sh"
FM_HOME="$tmp/firstmate"
LAB_TMUX_DIR=
cleanup() {
  local rc=$?
  trap - EXIT
  if [ -n "$LAB_TMUX_DIR" ]; then
    TMUX_TMPDIR="$LAB_TMUX_DIR" tmux kill-server 2>/dev/null || true
  fi
  "$LAB_HOME_HELPER" teardown "$FM_HOME" || rc=1
  fm_test_cleanup
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
"$LAB_HOME_HELPER" create "$FM_HOME" >/dev/null || fail 'cannot create lab home'
LAB_TMUX_DIR=$("$LAB_HOME_HELPER" tmux-dir "$FM_HOME") || fail 'cannot create private tmux socket'
unset TMUX TMUX_PANE FM_ROOT_OVERRIDE HERDR_SESSION HERDR_PANE_ID
export FM_HOME TMUX_TMPDIR="$LAB_TMUX_DIR" FM_BACKEND=tmux FM_SPAWN_NO_GUARD=1
export FM_STATE_OVERRIDE="$FM_HOME/state" FM_DATA_OVERRIDE="$FM_HOME/data" FM_CONFIG_OVERRIDE="$FM_HOME/config"
export FM_PROJECTS_OVERRIDE="$FM_HOME/projects" TREEHOUSE_ROOT="$tmp/pool"
export HOME="$tmp/user" CODEX_HOME="$tmp/user/codex" CLAUDE_CONFIG_DIR="$tmp/user/claude"
export FM_ARCHIVE_TEST_LOG="$tmp/agent-path"
mkdir -p "$HOME/.config/treehouse" "$CODEX_HOME" "$CLAUDE_CONFIG_DIR" "$tmp/fakebin"
printf 'max_trees = 4\n' > "$HOME/.config/treehouse/config.toml"
printf 'codex\n' > "$FM_HOME/config/crew-harness"
printf 'manual\n' > "$FM_HOME/config/backlog-backend"
printf '20\nmax-load1 10000\npressure-file %s\n' "$tmp/beat.json" > "$FM_HOME/config/lane-capacity"
cat > "$tmp/beat.json" <<'JSON'
{"schema":"lookout.beat","schema_version":"1.0","host":"fixture","interval_s":3600,
 "machine":{"pressure":{"level":"ok","why":[]},"load":{"l1":1},
 "mem":{"avail_gb":30,"total_gb":32},"disks":[{"label":"home","free_gb":20}],"on_battery":false}}
JSON

export PATH="$tmp/fakebin:$PATH"
cat > "$tmp/fakebin/codex" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then printf 'codex-cli 0.171.0\n'; exit; fi
exec -a "$0" python3 -u -c '
from pathlib import Path
import os, sys
with open(os.environ["FM_ARCHIVE_TEST_LOG"], "a") as output:
    print(Path.cwd(), file=output)
print("Fixture worker ready", flush=True)
for line in sys.stdin:
    if line.strip() in ("/quit", "/exit"):
        break
'
SH
chmod +x "$tmp/fakebin/codex"
tmux -f /dev/null new-session -d -s firstmate -n supervisor -x 220 -y 50 || fail 'cannot start private tmux'
printf -v fixture_shell 'env PATH=%q bash --noprofile --norc -i' "$PATH"
tmux set-option -g default-command "$fixture_shell" || fail 'cannot configure the fixture shell'

project="$tmp/project"
git init -qb main "$project" || fail 'cannot create fixture repo'
fm_git_config_identity "$project"
printf 'base\n' > "$project/partial"
printf 'tracked file\n' > "$project/conflict"
git -C "$project" add partial conflict || fail 'cannot stage fixture base'
git -C "$project" commit -qm fixture || fail 'cannot commit fixture base'
pool() { (cd "$project" && treehouse "$@"); }
meta() { sed -n "s/^$2=//p" "$FM_HOME/state/$1.meta" | tail -1; }

fixture() { # <task> <seconds idle> <parked|review|active> [<kind>] -> copy
  local id=$1 idle=$2 state=$3 kind=${4:-ship} copy socket
  copy=$(pool get --lease --no-fetch --lease-holder "firstmate:$id") || return 1
  socket=$(tmux display-message -p '#{socket_path}') || return 1
  fm_test_spawn_brief "$FM_HOME" "$id"
  cat > "$FM_HOME/state/$id.meta" <<EOF
kind=$kind
mode=local-only
yolo=off
harness=codex
model=codex-test
effort=high
backend=tmux
window=firstmate:fm-$id
project=$project
worktree=$copy
spawn_gen=fixture-$id
process_scope=$FM_HOME/state/$id:fixture-$id
branch=fm/$id
base_branch=main
EOF
  printf 'Resume the fixture and read its inbox.\n' > "$FM_HOME/data/$id/park-note.md"
  case "$state" in
    review)
      git -C "$copy" switch -qc "fm/$id" || return 1
      git -C "$copy" commit --allow-empty -qm 'unlanded delivery' || return 1
      printf 'done: ready in branch fm/%s\n' "$id" > "$FM_HOME/state/$id.status"
      ;;
    active) printf 'working: editing\n' > "$FM_HOME/state/$id.status" ;;
    parked) printf 'paused: fixture awaiting a response\n' > "$FM_HOME/state/$id.status" ;;
  esac
  if [ "$state" != active ]; then
    cat "$FM_HOME/state/$id.meta" > "$FM_HOME/state/$id.parked"
    printf 'park_phase=parked\npark_tmux_socket=%s\n' "$socket" >> "$FM_HOME/state/$id.parked"
  fi
  python3 - "$FM_HOME/state" "$id" "$idle" <<'PY'
import os, sys, time
from pathlib import Path
state, task, idle = sys.argv[1:]
stamp = time.time() - int(idle)
for suffix in (".meta", ".parked", ".status"):
    p = Path(state) / (task + suffix)
    if p.exists():
        os.utime(p, (stamp, stamp))
PY
  printf '%s\n' "$copy"
}

test_preserving_pressure_and_reconciliation() {
  local oldest younger missing finished baseline out rc backlog id kind
  local -x project="$tmp/retirement-project"
  git init -qb main "$project" || fail 'cannot initialize retirement project'
  fm_git_config_identity "$project"
  git -C "$project" commit -qm base --allow-empty || fail 'cannot commit retirement base'
  fm_test_tasks_toml "$FM_HOME/.tasks.toml"
  backlog="$FM_HOME/data/backlog.md"
  printf '# Backlog\n' > "$backlog"
  rm -f -- "$FM_HOME/config/backlog-backend"

  oldest=$(fixture reclaim-oldest 900 parked) || fail 'cannot lease oldest parked copy'
  younger=$(fixture reclaim-younger 400 parked) || fail 'cannot lease younger parked copy'
  missing=$(fixture missing-row 600 parked) || fail 'cannot lease copy without a row'
  finished=$(fixture finished-branch 700 review) || fail 'cannot lease branch-ready copy'
  baseline=$(git -C "$finished" rev-parse HEAD)
  git -C "$oldest" switch -qc fm/reclaim-oldest || fail 'cannot create parked branch'
  git -C "$younger" switch -qc fm/reclaim-younger || fail 'cannot create younger branch'
  git -C "$missing" switch -qc fm/missing-row || fail 'cannot create orphan branch'
  printf 'pending work\n' > "$oldest/pending"
  printf 'orphan work\n' > "$missing/pending"
  for id in reclaim-oldest reclaim-younger finished-branch reclaim-ready; do
    kind=ship; [ "$id" != reclaim-ready ] || kind=scout
    FM_HOME="$FM_HOME" "$ROOT/bin/fm-tasks-axi.sh" add "$id" "$id" --kind "$kind" --repo retirement-project >/dev/null ||
      fail "cannot add backlog item $id"
    [ "$id" = reclaim-ready ] || tasks-axi start "$id" --file "$backlog" >/dev/null || fail "cannot start $id"
  done
  fm_test_spawn_brief "$FM_HOME" reclaim-ready

  if [ "${FM_TEST_ONLY:-}" != reconcile_records ]; then
    printf '1\nFleet pause\nreclaim-ready\n' > "$FM_HOME/state/.pause-general"
    rc=0
    out=$(bash "$ROOT/bin/fm-spawn.sh" reclaim-ready "$project" --scout --harness codex --model codex-test --effort high 2>&1) || rc=$?
    expect_code 0 "$rc" "the full pool blocked native admission: $out"
    rm -f -- "$FM_HOME/state/.pause-general"
    assert_equals "$oldest" "$(meta reclaim-ready worktree)" 'the new worker did not take the oldest parked copy'
    assert_absent "$FM_HOME/state/reclaim-oldest.meta" 'preserving close left the old worker in flight'
    assert_equals 'pending work' "$(git -C "$project" show fm/reclaim-oldest:pending)" 'parked work did not survive the return'
    assert_equals "$younger" "$(meta reclaim-younger worktree)" 'a younger parked worker was reclaimed'
    assert_grep 'preserved-branch:fm/reclaim-oldest' "$backlog" 'the parked task lost its resume receipt'
    pass 'a full pool preserves the oldest parked copy and admits the ready worker'
  fi
  if [ "${FM_TEST_ONLY:-}" != preserve_under_pressure ]; then
    git -C "$project" branch fm/missing-copy main || fail 'cannot create retained branch without a copy'
    for suffix in meta parked status; do
      sed -e 's/missing-row/missing-copy/g' -e "s|^worktree=.*|worktree=$tmp/already-gone-copy|" \
        "$FM_HOME/state/missing-row.$suffix" > "$FM_HOME/state/missing-copy.$suffix"
    done
    local faultbin="$tmp/retirement-faultbin" real_treehouse
    real_treehouse=$(command -v treehouse) || fail 'cannot locate Treehouse'
    mkdir -p "$faultbin"
    cat > "$faultbin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "$1" = return ] && [ "${!#}" = "$FM_TEST_RETURN_COPY" ] && [ ! -e "$FM_TEST_RETURN_RECEIPT" ]; then
  "$FM_TEST_REAL_TREEHOUSE" "$@" || exit $?
  touch "$FM_TEST_RETURN_RECEIPT"
  exit 1
fi
exec "$FM_TEST_REAL_TREEHOUSE" "$@"
SH
    chmod +x "$faultbin/treehouse"
    # Each maintenance pass closes at most one copy. Earlier cases in the
    # same lab can leave older candidates, and one return loses its reply.
    local -a passes=("$FM_HOME/state/"*.meta retry)
    for _ in "${passes[@]}"; do
      if [ ! -e "$FM_HOME/state/missing-row.meta" ] && [ ! -e "$FM_HOME/state/missing-copy.meta" ] &&
         [ ! -e "$FM_HOME/state/finished-branch.meta" ]; then break; fi
      out=$(PATH="$faultbin:$PATH" FM_TEST_RETURN_COPY="$finished" FM_TEST_REAL_TREEHOUSE="$real_treehouse" \
        FM_TEST_RETURN_RECEIPT="$tmp/returned-before-interruption" \
        bash "$ROOT/bin/fm-worktree-archive.sh" maintain 2>&1) || fail "maintenance failed: $out"
      printf '%s\n' "$out"
    done
    assert_absent "$FM_HOME/state/missing-row.meta" 'maintenance left metadata for a missing backlog item'
    assert_absent "$FM_HOME/state/missing-row.parked" 'maintenance left parked state for a missing backlog item'
    assert_absent "$FM_HOME/state/missing-copy.meta" 'maintenance left a record whose copy was already gone'
    assert_equals 'orphan work' "$(git -C "$project" show fm/missing-row:pending)" 'maintenance lost orphaned edits'
    assert_present "$tmp/returned-before-interruption" 'the fixture did not interrupt the close after return'
    assert_absent "$FM_HOME/state/finished-branch.meta" 'maintenance left a branch-ready worker in flight'
    assert_equals "$baseline" "$(git -C "$project" rev-parse refs/heads/fm/finished-branch)" 'maintenance changed the ready branch'
    assert_grep 'preserved-branch:fm/finished-branch; remaining:' "$backlog" 'maintenance lost the delivery pointer'
    jq -e --arg head "$baseline" '.progress_record.gates["branch-ready"] |
      .source == "delivery.accepted-ready-head" and .head == $head' \
      "$FM_HOME/data/finished-branch/presentation.json" >/dev/null || fail 'maintenance lost the accepted delivery head'
    assert_equals "$younger" "$(meta reclaim-younger worktree)" 'maintenance touched unfinished work still in the backlog'
    pass 'maintenance retires absent and branch-ready records without deleting their work'
  fi
}

case "${FM_TEST_ONLY:-}" in
  preserve_under_pressure|reconcile_records) test_preserving_pressure_and_reconciliation; exit ;;
esac

active=$(fixture active 130000 active) || fail 'active fixture'
review=$(fixture review 120000 review) || fail 'review fixture'
old=$(fixture old 110000 parked) || fail 'old fixture'
young=$(fixture young 100000 parked) || fail 'younger fixture'
printf 'active local data\n' > "$active/active-local"
printf 'review local data\n' > "$review/review-local"
git -C "$old" switch -qc fm/old || fail 'old branch'
git -C "$old" commit --allow-empty -qm 'separate work' || fail 'old commit'
old_head=$(git -C "$old" rev-parse HEAD)
printf 'indexed\n' > "$old/partial"
git -C "$old" add partial || fail 'stage'
printf 'working\n' > "$old/partial"
printf 'new file\n' > "$old/local"
for stage in 1 2 3; do
  blob=$(printf 'conflict stage %s\n' "$stage" | git -C "$old" hash-object -w --stdin) ||
    fail 'write transient conflict blob'
  printf '100644 %s %s\tconflict\n' "$blob" "$stage" >> "$tmp/conflict-index"
done
git -C "$old" rm -q --cached conflict || fail 'prepare conflict fixture index'
git -C "$old" update-index --index-info < "$tmp/conflict-index" || fail 'stage synthetic conflict'
printf 'resolved conflict\n' > "$old/conflict"
git -C "$old" add conflict || fail 'resolve synthetic conflict'
assert_equals "$(cat "$tmp/conflict-index")" "$(git -C "$old" ls-files --resolve-undo -- conflict)" 'fixture lost resolve-undo stages'
python3 - "$old" "$young" <<'PY'
import os, subprocess, sys, time
from pathlib import Path
for path, idle in zip(sys.argv[1:], (110000, 100000)):
    stamp = time.time() - idle - 10
    for name in ("index", "logs/HEAD"):
        git_path = subprocess.check_output(
            ["git", "-C", path, "rev-parse", "--path-format=absolute", "--git-path", name],
            text=True,
        ).strip()
        if Path(git_path).exists():
            os.utime(git_path, (stamp, stamp))
    for file in Path(path).iterdir():
        if file.name != ".git":
            os.utime(file, (stamp, stamp))
    os.utime(path, (stamp, stamp))
PY

spawn="$ROOT/bin/fm-spawn.sh"
control="$ROOT/bin/fm-control.sh"
archiver="$ROOT/bin/fm-worktree-archive.sh"
export FM_ARCHIVE_REAL_PYTHON FM_ARCHIVE_INTERRUPT_INDEX="$tmp/interrupt-index"
FM_ARCHIVE_REAL_PYTHON=$(command -v python3)
mkdir "$tmp/faultbin"
cat > "$tmp/faultbin/python3" <<'SH'
#!/usr/bin/env bash
case "${1:-}:${2:-}" in
  */fm-worker-processes.py:archive-gone)
    [ "${FM_ARCHIVE_UNKNOWN_PROCESS:-0}" != 1 ] || exit 2 ;;
  */fm-worktree-custody.py:restore)
    if [ -e "$FM_ARCHIVE_INTERRUPT_INDEX" ]; then
      rm -- "$FM_ARCHIVE_INTERRUPT_INDEX"
      exec "$FM_ARCHIVE_REAL_PYTHON" -B - "$@" <<'PY'
import os
import runpy
import sys

link = os.link
def interrupt_after_lock(source, destination):
    link(source, destination)
    if os.path.basename(destination) == 'index.lock':
        os._exit(91)
os.link = interrupt_after_lock
sys.argv.pop(0)
runpy.run_path(sys.argv[0], run_name='__main__')
PY
    fi ;;
esac
exec "$FM_ARCHIVE_REAL_PYTHON" "$@"
SH
chmod +x "$tmp/faultbin/python3"
out=$(PATH="$tmp/faultbin:$PATH" FM_ARCHIVE_UNKNOWN_PROCESS=1 bash "$archiver" oldest "$project" 2>&1)
rc=$?
expect_code 75 "$rc" "an unknown process identity authorized a release: $out"
assert_equals "$old" "$(meta old worktree)" 'an identity read failure retired the old copy'
assert_equals '' "$(meta old archive_ref)" 'an identity read failure started a return'
pass 'automatic return retains a copy when absence of writers is unknown'

service_records="$FM_HOME/state/.post-install-continuations"
mkdir -p "$service_records"
installed_head=$(git -C "$project" rev-parse main)
touch "$service_records/old-$installed_head.unverified" "$service_records/young-$installed_head.unverified"
out=$(bash "$archiver" oldest "$project" 2>&1)
rc=$?
expect_code 75 "$rc" "pending service verification did not protect the deliveries: $out"
assert_equals "$old" "$(meta old worktree)" 'archive moved the copy of a pending service verification'
rm -- "$service_records/old-$installed_head.unverified" "$service_records/young-$installed_head.unverified"
pass 'a landed service verification retains its worktree until verified'

fm_test_spawn_brief "$FM_HOME" new
out=$(bash "$spawn" new "$project" --scout --harness codex --model codex-test --effort high 2>&1)
rc=$?
expect_code 0 "$rc" "normal dispatch did not reclaim its oldest eligible copy: $out"
assert_contains "$out" 'Archived task old in refs/firstmate/archive/' 'the pool-full dispatch did not archive the oldest eligible task'
assert_equals "$old" "$(meta new worktree)" 'new worker did not use the returned copy'
assert_equals '' "$(meta old worktree)" 'archived task still owns its old path'
assert_equals "$young" "$(meta young worktree)" 'younger parked task was archived first'
assert_equals "$review" "$(meta review worktree)" 'pending delivery lost its copy'
assert_equals "$active" "$(meta active worktree)" 'active task lost its copy'
assert_equals 'active local data' "$(cat "$active/active-local")" 'active work changed'
assert_equals 'review local data' "$(cat "$review/review-local")" 'pending delivery changed'
assert_equals "$old_head" "$(git -C "$project" rev-parse fm/old)" 'archive moved the task branch'
pass 'a full pool returns the oldest eligible copy and starts a new worker'

# Rechecking a general pause must leave the new occupant of the returned
# path alone. A missing or tampered archive still refuses the acknowledgement.
epoch=$(date +%s)
printf '%s\nfixture\n' "$epoch" > "$FM_HOME/state/.pause-general"
before=$(git -C "$old" rev-parse HEAD) || fail 'new occupant HEAD'
cp "$FM_HOME/state/old.meta" "$tmp/archive.expected"
printf 'archive_gen=changed\n' >>"$FM_HOME/state/old.meta"
if FM_GENERAL_PAUSE_EPOCH="$epoch" bash "$control" old park >"$tmp/unverified" 2>&1; then
  fail 'an ambiguous archive generation confirmed a pause'
fi
cp "$tmp/archive.expected" "$FM_HOME/state/old.meta"
out=$(FM_GENERAL_PAUSE_EPOCH="$epoch" bash "$control" old park 2>&1)
rc=$?
expect_code 0 "$rc" "a verified archived worker could not settle under pause: $out"
assert_grep "park_pause_epoch=$epoch" "$FM_HOME/state/old.parked" 'missing pause receipt'
cmp "$tmp/archive.expected" "$FM_HOME/state/old.meta" || fail 'pause rewrote the archive'
assert_equals "$old" "$(meta new worktree)" 'pause touched the reclaimed slot'
assert_equals "$before" "$(git -C "$old" rev-parse HEAD)" 'pause changed the new occupant'
rm -f "$FM_HOME/state/.pause-general"
pass 'pause confirms a verified archived worker without reclaiming its previous path'
if [ "${FM_TEST_ONLY:-}" = archived-pause ]; then exit 0; fi

touch "$FM_HOME/state/young.parked"
out=$(bash "$control" old resume 2>&1)
rc=$?
expect_code 75 "$rc" "resume did not wait for the exhausted pool: $out"
assert_contains "$out" 'is full' 'resume did not explain pool pressure'
assert_grep "$old_head" <(git -C "$project" rev-parse "$(meta old archive_ref)^") 'wait lost archived HEAD'
python3 - "$FM_HOME/state/young.parked" <<'PY'
import os, sys, time
stamp = time.time() - 100000
os.utime(sys.argv[1], (stamp, stamp))
PY
out=$(bash "$archiver" sweep 2>&1)
rc=$?
expect_code 0 "$rc" "ordinary maintenance did not release the next eligible copy: $out"
assert_contains "$out" 'Archived task young' 'maintenance released the wrong copy'

# The review copy is unlanded, so every sweep refuses it. An unchanged refusal
# stands; a changed record reopens it. The marker's inode shows a rewrite.
refusal="$FM_HOME/state/worktree-archive-refused/review"
inode() { python3 -c 'import os, sys; print(os.stat(sys.argv[1]).st_ino)' "$1"; }
python3 - "$review" <<'PY'
import os, subprocess, sys, time
from pathlib import Path
stamp = time.time() - 120000
for name in ("index", "logs/HEAD"):
    git_path = subprocess.check_output(
        ["git", "-C", sys.argv[1], "rev-parse", "--path-format=absolute", "--git-path", name], text=True).strip()
    if Path(git_path).exists():
        os.utime(git_path, (stamp, stamp))
for file in Path(sys.argv[1]).iterdir():
    if file.name != ".git":
        os.utime(file, (stamp, stamp))
os.utime(sys.argv[1], (stamp, stamp))
PY
out=$(bash "$archiver" sweep 2>&1)
rc=$?
expect_code 75 "$rc" "a sweep released an unlanded delivery: $out"
assert_present "$refusal" 'the sweep did not keep its refusal'
first=$(inode "$refusal")
out=$(bash "$archiver" sweep 2>&1)
rc=$?
expect_code 75 "$rc" "an unchanged refusal did not stand: $out"
assert_equals "$first" "$(inode "$refusal")" 'the sweep re-evaluated an unchanged refusal'
touch "$FM_HOME/data/review"
out=$(bash "$archiver" sweep 2>&1)
rc=$?
expect_code 75 "$rc" "a changed record released an unlanded delivery: $out"
[ "$first" != "$(inode "$refusal")" ] || fail 'a changed record did not reopen the refusal'
assert_equals "$review" "$(meta review worktree)" 'the reopened refusal lost the pending delivery'
pass 'a sweep keeps an unchanged refusal until its records change'
# Later cases expect the review copy to stay recent, as its fixture made it.
touch "$(git -C "$review" rev-parse --path-format=absolute --git-path logs/HEAD)" || fail 'refresh the review copy'

# GC may refresh the remaining worktrees' reflog mtimes, so prune once both
# age-based returns are complete and the resolved index has left its old slot.
git -C "$project" gc --prune=now || fail 'prune the disposable repository after returning the copy'
mkdir -p "$FM_HOME/state/old.inbox"
printf 'durable order\n' > "$FM_HOME/state/old.inbox/001.msg"
: > "$FM_ARCHIVE_INTERRUPT_INDEX"
cp "$FM_HOME/data/old/brief.md" "$tmp/original-brief" || fail 'cannot retain original instructions'
out=$(PATH="$tmp/faultbin:$PATH" bash "$control" old resume 2>&1)
rc=$?
expect_code 1 "$rc" "the interrupted index install did not stop the launch: $out"
interrupted_copy=$(meta old archive_restore_worktree)
interrupted_lock=$(git -C "$interrupted_copy" rev-parse --path-format=absolute --git-path index.lock) || fail 'locate interrupted index'
assert_present "$interrupted_lock" 'fixture did not interrupt with an installed index lock'
out=$(bash "$control" old resume 2>&1)
rc=$?
expect_code 75 "$rc" "resume failed to release its interrupted replacement: $out"
assert_absent "$interrupted_lock" 'resume left its interrupted index lock in place'
assert_contains "$out" 'Retained partial restore' 'resume lost the partial replacement custody receipt'
out=$(bash "$control" old resume 2>&1)
rc=$?
expect_code 0 "$rc" "native resume did not start after the pool had space: $out"
new_copy=$(meta old worktree)
assert_equals "$young" "$new_copy" 'resume failed to obtain a different copy'
assert_equals "$old_head" "$(git -C "$new_copy" rev-parse HEAD)" 'resume changed HEAD'
assert_equals 'indexed' "$(git -C "$new_copy" show :partial)" 'resume changed staging'
assert_equals 'working' "$(cat "$new_copy/partial")" 'resume changed unstaged bytes'
assert_equals 'new file' "$(cat "$new_copy/local")" 'resume lost local file'
assert_present "$FM_HOME/state/old.inbox/001.msg" 'resume lost pending steering'
assert_absent "$FM_HOME/state/old.dispatch-wait" 'resume left a capacity wait'
assert_grep "$new_copy" "$FM_ARCHIVE_TEST_LOG" 'agent did not start in the restored copy'
assert_grep "Restored archive into $new_copy" "$FM_HOME/data/old/launch-brief.md" 'replacement instructions omitted the new copy'
assert_grep "Restored archive into $new_copy" "$FM_HOME/data/old/progress-notes.md" 'replacement history omitted the new copy'
cmp -s "$tmp/original-brief" "$FM_HOME/data/old/brief.md" || fail 'resume overwrote the original instructions'
assert_equals 1 "$(tmux list-windows -t firstmate -F '#{window_name}' | grep -Fxc fm-old)" 'more than one resumed worker'
assert_equals 1 "$(pool status --json | jq '[.[] | select(.lease_holder == "firstmate:old")] | length')" 'more than one replacement lease survived the retry'
pass 'native resume restores the archived branch, index, files and inbox in a different lease'
assert_equals 'resolved conflict' "$(git -C "$new_copy" show :conflict)" 'resume lost the staged resolution'
assert_equals "$(cat "$tmp/conflict-index")" "$(git -C "$new_copy" ls-files --resolve-undo -- conflict)" 'resume changed resolve-undo'
git -C "$new_copy" checkout -m -- conflict || fail 'cannot recreate the conflict after return, prune and native resume'
for stage in 1 2 3; do
  assert_equals "conflict stage $stage" "$(git -C "$new_copy" show ":$stage:conflict")" 'resume lost a conflict stage'
done
git -C "$new_copy" add conflict || fail 'resolve the reconstructed conflict for the remaining fixtures'
pass 'native return, prune and resume preserve all three conflict blobs'

fm_test_spawn_brief "$FM_HOME" waiting
wait_args=(waiting "$project" --scout --harness codex --model codex-test --effort high)
out=$(bash "$spawn" "${wait_args[@]}" 2>&1)
rc=$?
expect_code 75 "$rc" "dispatch did not defer without an eligible copy: $out"
assert_grep 'Treehouse pool is full' "$FM_HOME/state/waiting.dispatch-wait" 'waiting task lost the cause'
assert_absent "$FM_HOME/state/waiting.meta" 'the waiting worker was launched'
{ printf '%s\n' "$project"; printf '%s\0' "${wait_args[@]}"; } |
  cmp -s - "$FM_HOME/state/waiting.spawn-deferred" || fail 'capacity wait changed the original invocation'
other_project="$tmp/other-project"
git init -qb main "$other_project" || fail 'other project'
fm_git_config_identity "$other_project"
git -C "$other_project" commit --allow-empty -qm other || fail 'other project base'
fm_test_spawn_brief "$FM_HOME" other
out=$(bash "$spawn" other "$other_project" --scout --harness codex --model codex-test --effort high 2>&1)
rc=$?
expect_code 0 "$rc" "the full pool prevented a dispatch in another project: $out"
assert_present "$FM_HOME/state/waiting.spawn-deferred" 'a launch in another project cleared this wait'

# Free the synthetic reservation after proving dispatch did not touch it.
active_lease=$(pool status --json | jq -er --arg path "$active" '.[] | select(.path == $path) | .lease_id') || fail 'active lease'
pool return --force --if-lease-id "$active_lease" "$active" >/dev/null || fail 'fixture capacity did not clear'
mv "$FM_HOME/state/active.meta" "$tmp/retired-fixture.meta"
# The unrelated launch above has its own sample interval. Replay after that
# interval so the released lease is the only admission change under test.
if [ -f "$FM_HOME/state/.last-lane-launch" ]; then
  touch -t 200001010000 "$FM_HOME/state/.last-lane-launch" || fail 'cannot age the fixture launch'
fi
out=$(FM_AUTODISPATCH=1 FM_SPAWN_DEFERRED_RETRY=1 bash "$spawn" "${wait_args[@]}" 2>&1)
rc=$?
expect_code 0 "$rc" "native replay did not start the original invocation: $out"
assert_equals "$active" "$(meta waiting worktree)" 'replay did not use the newly available copy'
assert_equals 1 "$(tmux list-windows -t firstmate -F '#{window_name}' | grep -Fxc fm-waiting)" 'replay launched duplicate workers'
pass 'native capacity replay admits the saved dispatch once a separate lease ends'

# A distinct pool exercises failure recovery without touching the live fixture
# workers in the first one.
project="$tmp/retry-project"
git init -qb main "$project" || fail 'retry repository'
fm_git_config_identity "$project"
git -C "$project" commit --allow-empty -qm initial || fail 'retry repo base'
retry=$(fixture retry 130000 parked) || fail 'retry fixture'
printf 'original local bytes\n' > "$retry/local"
python3 - "$retry" <<'PY'
import os, subprocess, sys, time
from pathlib import Path
root = Path(sys.argv[1])
stamp = time.time() - 140000
for name in ("index", "logs/HEAD"):
    path = Path(subprocess.check_output(
        ["git", "-C", root, "rev-parse", "--path-format=absolute", "--git-path", name],
        text=True,
    ).strip())
    if path.exists():
        os.utime(path, (stamp, stamp))
os.utime(root / "local", (stamp, stamp))
PY
export FM_REAL_TREEHOUSE
FM_REAL_TREEHOUSE=$(command -v treehouse)
export FM_ARCHIVE_INTERRUPTION="$tmp/interruption"
# Limit the interrupted-provider fixture to the archiver commands. The
# private terminal was created before this wrapper's environment existed.
mkdir -p "$tmp/provider"
cat > "$tmp/provider/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = return ] && [ "${2:-}" = --help ] &&
   [ -f "$FM_ARCHIVE_INTERRUPTION" ] && grep -qx unsupported "$FM_ARCHIVE_INTERRUPTION"; then
    printf 'return <path> [--force]\n'
    exit 0
fi
if [ "${1:-}" = return ] && [ "${2:-}" != --help ] && [ -f "$FM_ARCHIVE_INTERRUPTION" ]; then
    mode=$(cat "$FM_ARCHIVE_INTERRUPTION")
    rm -- "$FM_ARCHIVE_INTERRUPTION"
    if [ "$mode" = partial ]; then
        last=
        for arg in "$@"; do last=$arg; done
        git -C "$last" reset --hard -q HEAD || exit 2
        exit 91
    fi
    "$FM_REAL_TREEHOUSE" "$@" || exit $?
    exit 92
fi
exec "$FM_REAL_TREEHOUSE" "$@"
SH
chmod +x "$tmp/provider/treehouse"

printf 'unsupported\n' > "$FM_ARCHIVE_INTERRUPTION"
out=$(PATH="$tmp/provider:$PATH" bash "$archiver" oldest "$project" 2>&1)
rc=$?
expect_code 75 "$rc" "archive authorized a provider without lease binding: $out"
assert_contains "$out" 'cannot bind return to the saved lease identity' 'missing provider diagnostic'
assert_equals "$retry" "$(meta retry worktree)" 'unsupported provider retired the existing copy'
assert_equals '' "$(meta retry archive_ref)" 'unsupported provider began an archive transaction'

printf 'partial\n' > "$FM_ARCHIVE_INTERRUPTION"
out=$(PATH="$tmp/provider:$PATH" bash "$archiver" oldest "$project" 2>&1)
rc=$?
expect_code 75 "$rc" "incomplete Treehouse return was acknowledged: $out"
archive_ref=$(meta retry archive_ref)
assert_equals 0 "$(meta retry archive_source_released)" 'partial return was published as complete'
assert_equals 'original local bytes' "$(git -C "$project" show "$archive_ref:file-0")" 'partial return lost the original data'
printf 'later local bytes\n' > "$retry/later"
printf 'after-return\n' > "$FM_ARCHIVE_INTERRUPTION"
out=$(PATH="$tmp/provider:$PATH" bash "$archiver" oldest "$project" 2>&1)
rc=$?
expect_code 75 "$rc" "a missing return acknowledgement was mistaken for completion: $out"
assert_equals 0 "$(meta retry archive_source_released)" 'missing acknowledgement retired the record'
assert_equals "$archive_ref" "$(meta retry archive_ref)" 'retry detached the original checkpoint from the task'
recovery_ref=$(meta retry archive_return_recovery_ref)
[ -n "$recovery_ref" ] || fail 'retry returned the copy without saving its later changes'
assert_equals 'later local bytes' "$(git -C "$project" show "$recovery_ref:file-0")" 'retry lost changes made after the interruption'
foreign=$(pool get --lease --no-fetch --lease-holder foreign) || fail 'allocate to foreign fixture'
assert_equals "$retry" "$foreign" 'fault injection did not reuse the original path'
printf 'foreign local bytes\n' > "$foreign/foreign-local"
foreign_lease=$(pool status --json | jq -er --arg path "$foreign" '.[] | select(.path == $path) | .lease_id')
out=$(bash "$archiver" oldest "$project" 2>&1)
rc=$?
expect_code 0 "$rc" "interrupted return did not reconcile: $out"
assert_equals 1 "$(meta retry archive_source_released)" 'interrupted return record stayed pending'
assert_equals "$foreign_lease" "$(pool status --json | jq -er --arg path "$foreign" '.[] | select(.path == $path) | .lease_id')" 'retry changed the replacement lease'
assert_equals 'foreign local bytes' "$(cat "$foreign/foreign-local")" 'retry touched the next holder'
out=$(bash "$archiver" oldest "$project" 2>&1)
rc=$?
expect_code 75 "$rc" "repeating reconciliation unexpectedly returned another copy: $out"
out=$(bash "$control" retry resume 2>&1)
rc=$?
expect_code 0 "$rc" "retry did not resume from the original checkpoint: $out"
restored_retry=$(meta retry worktree)
[ "$restored_retry" != "$foreign" ] || fail 'retry resumed in the copy owned by the next holder'
assert_equals 'original local bytes' "$(cat "$restored_retry/local")" 'resuming after interruption lost the original local change'
assert_equals 'later local bytes' "$(git -C "$project" show "$recovery_ref:file-0")" 'resume lost the recovery checkpoint'
pass 'interrupted return and resume preserve the original checkpoint, later changes and the next holder'

tasks="$ROOT/bin/fm-tasks-axi.sh"
bash "$tasks" add z-report-review 'Output with review metadata' --kind scout --repo firstmate >/dev/null || fail 'register reviewed fixture'
report_copy=$(fixture z-report-review 120000 parked scout) || fail 'pending report fixture'
printf 'report local bytes\n' > "$report_copy/report-local"
review_input="$tmp/review-input.json"
printf '{"outcome":{"role":"final","review":"needed"}}\n' > "$review_input"
review_status=$(bash "$tasks" presentation z-report-review --presentation-file "$review_input") || fail 'publish pending review'
assert_equals needed "$(jq -r '.presentation.outcome.review' <<< "$review_status")" 'fixture did not publish review through the owner'
age_report_copy() {
  python3 - "$FM_HOME/state" "$report_copy" <<'PY'
import os, subprocess, sys, time
from pathlib import Path
state, copy = map(Path, sys.argv[1:])
stamp = time.time() - 120000
paths = [state / ('z-report-review' + suffix) for suffix in ('.meta', '.parked', '.status')]
paths.append(copy / 'report-local')
for name in ('index', 'logs/HEAD'):
    paths.append(Path(subprocess.check_output(
        ['git', '-C', copy, 'rev-parse', '--path-format=absolute', '--git-path', name],
        text=True,
    ).strip()))
for path in paths:
    if path.exists():
        os.utime(path, (stamp, stamp))
PY
}
age_report_copy || fail 'age pending report'
out=$(bash "$archiver" oldest "$project" 2>&1)
rc=$?
expect_code 75 "$rc" "the pending review did not protect its worktree: $out"
assert_equals "$report_copy" "$(meta z-report-review worktree)" 'pending review lost its copy'

printf '{"outcome":{"role":"final","review":"done"}}\n' > "$review_input"
review_status=$(bash "$tasks" presentation z-report-review --presentation-file "$review_input") || fail 'publish completed review'
assert_equals 'done' "$(jq -r '.presentation.outcome.review' <<< "$review_status")" 'fixture did not complete review through the owner'
printf 'done: reviewed report\n' > "$FM_HOME/state/z-report-review.status"
age_report_copy || fail 'age completed report'
out=$(bash "$archiver" oldest "$project" 2>&1)
rc=$?
expect_code 0 "$rc" "the reviewed terminal task did not release its copy: $out"
assert_equals '' "$(meta z-report-review worktree)" 'reviewed task still holds a copy'
assert_equals 'report local bytes' "$(git -C "$project" show "$(meta z-report-review archive_ref):file-0")" 'the reviewed report lost its local bytes'
pass 'the native review declaration protects a parked task until its finished report is reviewed'

out=$(bash "$control" young resume 2>&1)
rc=$?
expect_code 75 "$rc" "the first resume did not wait for its full pool: $out"
spare=$(pool get --lease --no-fetch --lease-holder fixture-spare) || fail 'reserve third slot'
pool get --lease --no-fetch --lease-holder fixture-fourth >/dev/null || fail 'reserve last slot'
out=$(bash "$control" z-report-review resume 2>&1)
rc=$?
expect_code 75 "$rc" "the second resume did not enter the native queue: $out"
spare_lease=$(pool status --json | jq -er --arg path "$spare" '.[] | select(.path == $path) | .lease_id') || fail 'lookup spare lease'
pool return --force --if-lease-id "$spare_lease" "$spare" >/dev/null || fail 'reopen capacity in the second project'
touch -t 200001010000 "$FM_HOME/state/young.dispatch-wait" "$FM_HOME/state/z-report-review.dispatch-wait"
out=$(bash "$archiver" maintain 2>&1)
rc=$?
expect_code 0 "$rc" "the native maintenance pass failed: $out"
assert_present "$FM_HOME/state/young.dispatch-wait" 'a blocked resume lost its capacity receipt'
assert_absent "$FM_HOME/state/z-report-review.dispatch-wait" 'the first wait starved the second project'
assert_equals "$spare" "$(meta z-report-review worktree)" 'maintenance did not reassign the second task'
assert_equals 'report local bytes' "$(cat "$spare/report-local")" 'maintenance resume lost the archived report'
pass 'a full pool cannot starve a queued resume in another project'

test_preserving_pressure_and_reconciliation
