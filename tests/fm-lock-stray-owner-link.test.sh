#!/usr/bin/env bash
# A lock attempt that loses the race to another acquirer must not leave its
# link inside the winner's owner directory: such a link kept the winner's
# directory from being removed at release, and every later acquisition walked
# all of those leftovers again with several forks each.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
scratch=$(fm_test_tmproot fm-lock-stray-owner-link)
real_ln=$(command -v ln)
mkdir -p "$scratch/bin" "$scratch/state"
lock="$scratch/state/.race.lock"
winner="$scratch/state/.race.lock.owner.WINNER"
second="$scratch/state/.race.lock.owner.SECOND"

# The ln shim lets the real ln run, then emulates the other acquirers: the first
# winner releases and a second one takes the lock before the loser looks again.
cat > "$scratch/bin/ln" <<EOF
#!/usr/bin/env bash
"$real_ln" "\$@"
rc=\$?
if [ -e "$scratch/flip" ]; then
  rm -f "$scratch/flip" "$lock"
  "$real_ln" -s "$second" "$lock"
fi
exit \$rc
EOF
chmod +x "$scratch/bin/ln"

# The loser passed the existence check before the winner linked the lock, so
# the race is entered through the owner-directory step that follows it.
mkdir "$winner" "$second"
cat > "$scratch/bin/mktemp" <<EOF
#!/usr/bin/env bash
dir=\$(command -p mktemp "\$@") || exit
[ -e "$lock" ] || "$real_ln" -s "$winner" "$lock"
printf '%s\n' "\$dir"
EOF
chmod +x "$scratch/bin/mktemp"
: > "$scratch/flip"
PATH="$scratch/bin:$PATH" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_try_create "$2" && exit 7; exit 0' _ "$ROOT" "$lock" \
  || fail "the loser took a lock another acquirer already held"
strays=$(find "$winner" "$second" -mindepth 1 -type l 2>/dev/null)
[ -z "$strays" ] || fail "the losing attempt left a link inside another owner's directory: $strays"
leftover=$(find "$scratch/state" -maxdepth 1 -name '.race.lock.owner.*' ! -name '*.WINNER' ! -name '*.SECOND')
[ -z "$leftover" ] || fail "the losing attempt left its own owner directory: $leftover"
pass "a losing lock attempt leaves nothing inside the winner's owner directory"

# Releasing an owner directory that already holds such a link still removes it.
rm -f "$lock"
rm -rf "$winner" "$second"
bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_try_acquire "$2" || exit 9
  owner=$(readlink "$2")
  ln -s "$2.owner.LOSER1" "$owner/.race.lock.owner.LOSER1"
  fm_lock_release "$2"' _ "$ROOT" "$lock" || fail "the holder could not take and release the lock"
leftover=$(find "$scratch/state" -maxdepth 1 -name '.race.lock.owner.*')
[ -z "$leftover" ] || fail "a released owner directory holding a stray link stayed behind: $leftover"
pass "a released owner directory is removed even when it holds a stray link"

# Owner directories already left behind that way are reaped by the next winner.
for name in OLD001 OLD002 OLD003; do
  mkdir "$scratch/state/.race.lock.owner.$name"
  ln -s "$scratch/state/.race.lock.owner.X$name" "$scratch/state/.race.lock.owner.$name/.race.lock.owner.X$name"
  touch -h -t 202001010000 "$scratch/state/.race.lock.owner.$name/.race.lock.owner.X$name" 2>/dev/null || true
  touch -t 202001010000 "$scratch/state/.race.lock.owner.$name"
done
bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_try_acquire "$2" || exit 9; fm_lock_release "$2"' _ "$ROOT" "$lock" \
  || fail "the next acquirer could not take the lock"
leftover=$(find "$scratch/state" -maxdepth 1 -name '.race.lock.owner.*')
[ -z "$leftover" ] || fail "the next winner did not reap leftover owner directories: $leftover"
pass "the next winner reaps owner directories left behind by stray links"
