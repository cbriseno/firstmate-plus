#!/usr/bin/env bash
# Exercise recycling of an idle Treehouse slot and preservation of owned work.
set -eu
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
command -v treehouse >/dev/null || { echo 'skip: treehouse is unavailable'; exit 0; }
lab=$(fm_test_tmproot fm-pool-recycle)
repo="$lab/project"
export FM_HOME="$lab/home" TREEHOUSE_ROOT="$lab/pools"
mkdir -p "$repo" "$FM_HOME/state" "$FM_HOME/data" "$TREEHOUSE_ROOT"
git init -q -b main "$repo"
git -C "$repo" -c user.name=Fixture -c user.email=fixture@example.invalid commit -q --allow-empty -m base
printf 'max_trees = 1\n' > "$repo/treehouse.toml"
(cd "$repo" && SHELL=/bin/true treehouse get --no-fetch >/dev/null)
slot=$(cd "$repo" && treehouse status --json | python3 -c 'import json,sys; print(json.load(sys.stdin)[0]["path"])')
git -C "$slot" switch -qc saved
git -C "$slot" -c user.name=Fixture -c user.email=fixture@example.invalid commit -q --allow-empty -m saved
saved=$(git -C "$slot" rev-parse HEAD)
recycle="$ROOT/bin/fm-treehouse-recycle.sh"
diagnose="$ROOT/bin/fm-treehouse-diagnose.sh"
if (cd "$repo" && SHELL=/bin/true treehouse get --no-fetch >/dev/null 2>&1); then
  fail 'fixture did not exhaust the pool'
fi
printf 'worktree=%s\n' "$slot" > "$FM_HOME/state/owner.meta"
if bash "$recycle" "$repo" "$FM_HOME/state"; then fail 'recycled a recorded task copy'; fi
assert_contains "$(bash "$diagnose" "$repo")" 'Firstmate task record owner' 'diagnosis lost the owner from task context'
printf 'archive_restore_worktree=%s\n' "$slot" > "$FM_HOME/state/owner.meta"
if bash "$recycle" "$repo" "$FM_HOME/state"; then fail 'recycled a pending archive restore'; fi
assert_contains "$(bash "$diagnose" "$repo")" 'Firstmate task record owner' 'diagnosis lost the pending restore owner'
rm "$FM_HOME/state/owner.meta"
printf 'uncommitted\n' > "$slot/unsaved"
if bash "$recycle" "$repo" "$FM_HOME/state"; then fail 'recycled a dirty copy'; fi
rm "$slot/unsaved"
printf 'task=other\nhome=elsewhere\n' > "$(dirname "$slot")/.fm-slot-owner"
if bash "$recycle" "$repo" "$FM_HOME/state"; then fail 'recycled a claimed copy'; fi
rm "$(dirname "$slot")/.fm-slot-owner"
# A process that appears after selection must stop the return.
mkdir -p "$lab/bin"
FM_TEST_REAL_TREEHOUSE=$(command -v treehouse)
export FM_TEST_REAL_TREEHOUSE FM_TEST_COUNTER="$lab/status-count" FM_TEST_RETURNED="$lab/returned" FM_TEST_SLOT="$slot"
cat > "$lab/bin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "$*" = 'status --json' ]; then
  count=0
  [ ! -f "$FM_TEST_COUNTER" ] || count=$(cat "$FM_TEST_COUNTER")
  count=$((count + 1))
  printf '%s\n' "$count" > "$FM_TEST_COUNTER"
  case "${FM_TEST_STATUS_CASE:-late-process}:$count" in
    late-process:1) ;;
    late-process:*|active:*)
      "$FM_TEST_REAL_TREEHOUSE" status --json | jq '.[0].processes = [{"pid":1}]'
      exit "$?" ;;
    late-owner:1) ;;
    late-owner:*)
      printf 'task=late-owner\nhome=%s\n' "$FM_HOME" > "$(dirname "$FM_TEST_SLOT")/.fm-slot-owner" ;;
    unknown:*)
      "$FM_TEST_REAL_TREEHOUSE" status --json | jq 'del(.[0].processes, .[0].lease_id)'
      exit "$?" ;;
    legacy:*) exit 1 ;;
  esac
elif [ "${1:-}" = return ]; then
  : > "$FM_TEST_RETURNED"
fi
exec "$FM_TEST_REAL_TREEHOUSE" "$@"
SH
chmod +x "$lab/bin/treehouse"
if PATH="$lab/bin:$PATH" bash "$recycle" "$repo" "$FM_HOME/state"; then
  fail 'recycled a copy after a process appeared'
fi
[ ! -e "$FM_TEST_RETURNED" ] || fail 'return ran after a process appeared'
rm "$FM_TEST_COUNTER"
if PATH="$lab/bin:$PATH" FM_TEST_STATUS_CASE=late-owner bash "$recycle" "$repo" "$FM_HOME/state"; then
  fail 'recycled a copy after its owner appeared'
fi
[ ! -e "$FM_TEST_RETURNED" ] || fail 'return ran after an owner appeared'
rm "$(dirname "$slot")/.fm-slot-owner"
for status_case in active unknown legacy; do
  out=$(PATH="$lab/bin:$PATH" FM_TEST_STATUS_CASE="$status_case" bash "$diagnose" "$repo")
  case "$status_case" in
    active) assert_contains "$out" 'processes present' 'active process was not diagnosed' ;;
    unknown) assert_contains "$out" 'process state unknown' 'absent process field implied no processes' ;;
    legacy) assert_contains "$out" 'lease and process inventory unavailable' 'older inventory implied eligibility' ;;
  esac
  assert_not_contains "$out" 'candidate for supervised return' "$status_case was treated as idle"
  if PATH="$lab/bin:$PATH" FM_TEST_STATUS_CASE="$status_case" bash "$recycle" "$repo" "$FM_HOME/state"; then
    fail "recycled a copy with $status_case inventory"
  fi
done
[ ! -e "$FM_TEST_RETURNED" ] || fail 'return ran without a complete quiet inventory'
assert_contains "$(bash "$diagnose" "$repo")" 'candidate for supervised return' 'idle saved copy was not distinguished'
bash "$recycle" "$repo" "$FM_HOME/state" || fail 'idle saved copy was not recycled'
[ "$(git -C "$repo" rev-parse saved)" = "$saved" ] || fail 'saved branch changed'
(cd "$repo" && SHELL=/bin/true treehouse get --no-fetch >/dev/null) || fail 'pool did not allocate the recycled copy'
pass 'idle saved work is preserved while a full pool recycles its unowned slot'
