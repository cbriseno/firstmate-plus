#!/usr/bin/env bash
# A full pool returns a copy whose lease outlived its task record, and only a
# clean, quiet copy whose commit is preserved.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
for tool in treehouse jq; do
  command -v "$tool" >/dev/null || { printf 'skip: %s is required for the isolated pool\n' "$tool"; exit 0; }
done
TMP_ROOT=$(fm_test_tmproot fm-worktree-archive-orphan)

test_full_pool_returns_an_orphaned_lease() {
  local home=$TMP_ROOT/home project=$TMP_ROOT/project orphan dirty live duplicate out rc
  mkdir -p "$home/state" "$home/data" "$home/config" "$TMP_ROOT/user/.config/treehouse"
  printf 'max_trees = 4\n' > "$TMP_ROOT/user/.config/treehouse/config.toml"
  export HOME="$TMP_ROOT/user" TREEHOUSE_ROOT="$TMP_ROOT/pool" FM_HOME="$home"
  export FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config"
  git init -qb main "$project"
  git -C "$project" -c user.name=Test -c user.email=test@example.invalid commit -q --allow-empty -m base
  pool() { (cd "$project" && treehouse "$@"); }
  orphan=$(pool get --lease --no-fetch --lease-holder firstmate:gone-task) || fail 'cannot lease the orphan copy'
  dirty=$(pool get --lease --no-fetch --lease-holder firstmate:gone-dirty) || fail 'cannot lease the dirty copy'
  live=$(pool get --lease --no-fetch --lease-holder firstmate:live-task) || fail 'cannot lease the live copy'
  duplicate=$(pool get --lease --no-fetch --lease-holder firstmate:live-task) || fail 'cannot lease the duplicate copy'
  printf 'kind=ship\nproject=%s\nworktree=%s\n' "$project" "$live" > "$home/state/live-task.meta"
  printf 'unsaved\n' > "$dirty/unsaved-edit"
  # A fresh lease may belong to a spawn that has not written its record yet.
  rc=0
  out=$(bash "$ROOT/bin/fm-worktree-archive.sh" oldest "$project" new-task 2>&1) || rc=$?
  [ "$rc" = 75 ] && [ "$(pool status --json | jq -r --arg path "$orphan" '.[] | select(.path == $path) | .status')" = leased ] \
    || fail "a lease younger than an hour was returned (status $rc): $out"
  export FM_WORKTREE_ARCHIVE_ORPHAN_AGE=0
  out=$(bash "$ROOT/bin/fm-worktree-archive.sh" oldest "$project" new-task 2>&1) || fail "a full pool kept its orphaned lease: $out"
  [ "$(pool status --json | jq -r --arg path "$orphan" '.[] | select(.path == $path) | .status')" = available ] \
    || fail "the orphaned clean copy is still leased: $out"
  out=$(bash "$ROOT/bin/fm-worktree-archive.sh" oldest "$project" new-task 2>&1) || fail "the duplicate lease was not returned: $out"
  assert_equals available "$(pool status --json | jq -r --arg path "$duplicate" '.[] | select(.path == $path) | .status')" \
    'the recorded copy kept an additional lease in use'
  rc=0
  out=$(bash "$ROOT/bin/fm-worktree-archive.sh" oldest "$project" new-task 2>&1) || rc=$?
  [ "$rc" = 75 ] || fail "a second pass did not report that nothing else is safe to return (status $rc): $out"
  [ -f "$dirty/unsaved-edit" ] || fail 'the dirty orphan lost its unsaved edit'
  [ "$(pool status --json | jq -r --arg path "$dirty" '.[] | select(.path == $path) | .lease_holder')" = firstmate:gone-dirty ] \
    || fail 'a dirty orphan was returned'
  [ "$(pool status --json | jq -r --arg path "$live" '.[] | select(.path == $path) | .lease_holder')" = firstmate:live-task ] \
    || fail 'a copy with a task record was returned'
  pass 'a full pool returns only a clean orphaned lease'
}

test_full_pool_returns_an_orphaned_lease
