#!/usr/bin/env bash
# Every watcher round reads its memo tables once per task: the scan rows of
# fm-watch-inputs.py (primary actions, waits, signals, turns, heartbeats,
# completion, queue status) and the backlog wait view. A live fleet keeps a
# few hundred tasks in each table, so a read whose cost grows with the table
# turns every round into seconds of CPU. These tests pin what each read
# returns and that a few hundred reads of a few-hundred-row table stay cheap.
# shellcheck disable=SC2016 # each script below runs in the watcher shell
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-scan-index)
trap 'fm_test_remove_tree "$TMP_ROOT"' EXIT

# CPU seconds a watcher shell may spend on the bounded workloads below; the
# indexed reads need well under one second.
CPU_LIMIT=10
ROWS=600

make_home() {
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/config" "$home/data"
  printf '%s\n' "$home"
}

# Run a script in a watcher shell for <home>. The scan producer is replaced by
# a function that prints the file named after its scope in <home>/scan.
in_watcher() { # <home> <script>
  local home=$1
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_DATA_OVERRIDE="$home/data" CPU_LIMIT="$CPU_LIMIT" ROWS="$ROWS" bash -c '
    . "$1/bin/fm-watch.sh"
    python3() {
      if [ "$1" = "$SCRIPT_DIR/fm-watch-inputs.py" ]; then cat "$SCAN_DIR/$2"; else command python3 "$@"; fi
    }
    WATCH_BACKLOG_PROBED=1 WATCH_BACKLOG_SIG=sig-a
    SCAN_DIR=$2
    eval "$3"
  ' _ "$ROOT" "$home/scan" "$2"
}

test_scan_lookup_returns_each_task_row() {
  local home out
  home=$(make_home lookup)
  mkdir -p "$home/scan"
  printf 'a.b-c_d\tsig1\t5\t0\nzz\tsig2\nbad id\tx\nzz\tdup\nempty\t\na-b\tdash\na_2b\tunder\na.b\tdot\n' > "$home/scan/actions"
  printf 'zz\twait-sig\n' > "$home/scan/waits"
  out=$(in_watcher "$home" '
    watcher_scan_inputs actions 0
    outer=$watch_scan_rows
    for t in a.b-c_d zz empty nope "" a-b a_2b a.b; do
      watcher_scan_lookup "$t"
      printf "[%s] %s|%s\n" "$t" "$scan_sig" "$scan_prior"
    done
    watch_scan_rows=; watcher_scan_inputs waits 0
    watcher_scan_lookup zz; printf "waits zz %s\n" "$scan_sig"
    watcher_scan_lookup a-b; printf "waits a-b [%s]\n" "$scan_sig"
    watch_scan_rows=$outer; watcher_scan_lookup zz; printf "outer zz %s\n" "$scan_sig"
    printf "b\tnew\n" > "$SCAN_DIR/actions"
    watcher_scan_inputs actions 0
    watcher_scan_lookup zz; printf "reloaded zz [%s]\n" "$scan_sig"
    watcher_scan_lookup b; printf "reloaded b %s\n" "$scan_sig"
  ') || fail "the scan lookup script failed: $out"
  assert_equals "$(printf '%s\n' \
    "[a.b-c_d] sig1|sig1	5	0" \
    "[zz] sig2|" \
    "[empty] |" \
    "[nope] |" \
    "[] |" \
    "[a-b] dash|" \
    "[a_2b] under|" \
    "[a.b] dot|" \
    "waits zz wait-sig" \
    "waits a-b []" \
    "outer zz sig2" \
    "reloaded zz []" \
    "reloaded b new")" "$out" 'scan lookups did not return the first row of each task in their own table'
  pass 'watcher: scan lookups return the first row of each task and only from the loaded table'
}

test_scan_lookups_stay_cheap_on_a_large_table() {
  local home i out
  home=$(make_home scan-cost)
  mkdir -p "$home/scan"
  i=0
  while [ "$i" -lt "$ROWS" ]; do
    printf 'task-%04d-example.name\t%064d\t1700000000\t0\t0\t0\t0\n' "$i" "$i"
    i=$((i + 1))
  done > "$home/scan/actions"
  out=$(in_watcher "$home" '
    ulimit -t "$CPU_LIMIT"
    watcher_scan_inputs actions 0
    i=0 hits=0
    while [ "$i" -lt "$ROWS" ]; do
      printf -v t "task-%04d-example.name" "$((ROWS - 1 - i))"
      watcher_scan_lookup "$t"
      [ -n "$scan_prior" ] && hits=$((hits + 1))
      i=$((i + 1))
    done
    echo "hits=$hits"
  ' 2>&1) || fail "$ROWS scan lookups did not finish within $CPU_LIMIT CPU seconds: $out"
  assert_equals "hits=$ROWS" "$out" 'scan lookups on a large table missed rows'
  pass 'watcher: scan lookups on a large table stay within a CPU bound'
}

test_backlog_wait_view_reads_by_task() {
  local home i out
  home=$(make_home backlog)
  {
    printf 'sig-a\n'
    i=0
    while [ "$i" -lt "$ROWS" ]; do
      printf 'task-%04d-example.name=%s\n' "$i" "$((i % 7))"
      i=$((i + 1))
    done
    printf 'odd=12\n'
  } > "$home/state/.backlog-wait-state"
  out=$(in_watcher "$home" '
    ulimit -t "$CPU_LIMIT"
    i=0 sum=0 osum=0
    while [ "$i" -lt "$ROWS" ]; do
      printf -v t "task-%04d-example.name" "$i"
      rc=0; fm_watch_backlog_wait_state "$t" || rc=$?
      orc=0; fm_watch_backlog_wait_state "$t" obligation || orc=$?
      sum=$((sum + rc)) osum=$((osum + orc))
      i=$((i + 1))
    done
    echo "sum=$sum osum=$osum"
  ' 2>&1) || fail "$ROWS backlog wait reads did not finish within $CPU_LIMIT CPU seconds: $out"
  # Per block of seven: 0 1 2 3 4 5 6 reads 0 1 2 3 1 1 0 (=8), obligation reads 21.
  local blocks=$((ROWS / 7)) rest=$((ROWS % 7)) want=0 owant=0 k=0
  want=$((blocks * 8)) owant=$((blocks * 21))
  while [ "$k" -lt "$rest" ]; do
    case $k in 4|5) want=$((want + 1)) ;; 6) ;; *) want=$((want + k)) ;; esac
    owant=$((owant + k))
    k=$((k + 1))
  done
  assert_equals "sum=$want osum=$owant" "$out" 'backlog wait reads did not return each task state'
  pass 'watcher: backlog wait reads return each task state within a CPU bound'
}

test_scan_lookup_returns_each_task_row
test_scan_lookups_stay_cheap_on_a_large_table
test_backlog_wait_view_reads_by_task
