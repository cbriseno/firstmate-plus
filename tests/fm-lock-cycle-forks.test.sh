#!/usr/bin/env bash
# An uncontended lock acquire and release, which the watcher and its helpers
# run about once a second, must not read the lock link back with readlink or
# nest command substitutions: each such read or nesting is a process the
# shared machine pays for on every cycle. A link whose owner directory a
# reaper renamed must still be recognized from its recorded target.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
scratch=$(fm_test_tmproot fm-lock-cycle-forks)
mkdir -p "$scratch/bin"

# Each shim logs its name, then runs the real command.
for name in readlink mktemp ln rm rmdir perl; do
  real=$(command -v "$name") || fail "$name is not installed"
  cat > "$scratch/bin/$name" <<EOF
#!/bin/sh
printf '%s\n' $name >> "\$FM_LOCK_CYCLE_LOG"
exec "$real" "\$@"
EOF
  chmod +x "$scratch/bin/$name"
done

cat > "$scratch/cycle.sh" <<'SH'
. "$1/bin/fm-wake-lib.sh"
lock=$2/x.lock
deepest=0
set -T
trap '[ "$BASH_SUBSHELL" -le "$deepest" ] || deepest=$BASH_SUBSHELL' DEBUG
fm_lock_try_acquire "$lock" || exit 9
fm_lock_release "$lock"
trap - DEBUG
printf '%s\n' "$deepest" > "$3"
[ ! -e "$lock" ] && [ ! -L "$lock" ] || exit 8
! compgen -G "$lock.owner.*" >/dev/null || exit 7
SH

cat > "$scratch/discard.sh" <<'SH'
. "$1/bin/fm-wake-lib.sh"
lock=$2/controlled.lock
fm_lock_try_acquire "$lock" || exit 1
owner=$FM_LOCK_OWNER_DIR
printf '%s\n' 'outside' > "$2/outside"
printf '%s\n' 'ordinary file' > "$owner/keep.owner.file"
mkdir "$owner/pid.next"
ln -s ../outside "$owner/.old.owner.link"
fm_lock_release "$lock" || exit 2
[ ! -e "$lock" ] && [ ! -L "$lock" ] && [ ! -e "$owner/pid" ] &&
  [ ! -L "$owner/.old.owner.link" ] && [ -d "$owner/pid.next" ] &&
  [ "$(< "$owner/keep.owner.file")" = 'ordinary file' ] &&
  [ "$(< "$2/outside")" = 'outside' ]
SH

cat > "$scratch/tombstone.sh" <<'SH'
. "$1/bin/fm-wake-lib.sh"
owner=$2/t.lock.owner.abc
mkdir "$owner"
ln -s "$owner" "$2/t.lock"
fm_lock_points_to_owner "$2/t.lock" "$owner" || exit 3
mv "$owner" "$owner.reaped.1"
fm_lock_points_to_owner "$2/t.lock" "$owner" || exit 4
fm_lock_points_to_owner "$2/t.lock" "$owner.reaped.1" && exit 5
fm_lock_points_to_owner "$owner.reaped.1" "$owner.reaped.1" && exit 6
exit 0
SH

seen=''
for interpreter in "${BASH:-bash}" /bin/bash "$(command -v bash 2>/dev/null || true)"; do
  [ -n "$interpreter" ] && [ -x "$interpreter" ] || continue
  # shellcheck disable=SC2016 # Expanded by the candidate interpreter.
  version=$("$interpreter" -c 'printf "%s" "$BASH_VERSION"' 2>/dev/null) || continue
  case " $seen " in *" $version "*) continue ;; esac
  seen="$seen $version"

  dir="$scratch/state-$version"
  mkdir -p "$dir"
  log="$scratch/log-$version"
  : > "$log"
  FM_LOCK_CYCLE_LOG=$log PATH="$scratch/bin:$PATH" FM_STATE_OVERRIDE="$dir" \
    "$interpreter" "$scratch/cycle.sh" "$ROOT" "$dir" "$scratch/depth-$version"
  rc=$?
  [ "$rc" -eq 0 ] || fail "Bash $version could not take and release a free lock (rc=$rc)"
  ran=$(tr '\n' ' ' < "$log")
  [ "$ran" = 'mktemp ln rm perl ' ] \
    || fail "Bash $version started more than one cleanup process for the owner directory: $ran"
  depth=$(cat "$scratch/depth-$version")
  [ "$depth" -le 1 ] || fail "Bash $version nested command substitutions $depth deep in one lock cycle"
  pass "Bash $version takes and releases a free lock without readlink or nested subshells"

  FM_STATE_OVERRIDE="$dir" "$interpreter" -u "$scratch/discard.sh" "$ROOT" "$dir" ||
    fail "Bash $version did not restrict owner cleanup to lock records and stray links"
  pass "Bash $version removes stray owner links and preserves foreign files and directories"

  tomb="$scratch/tomb-$version"
  mkdir -p "$tomb"
  "$interpreter" "$scratch/tombstone.sh" "$ROOT" "$tomb"
  rc=$?
  [ "$rc" -eq 0 ] || fail "Bash $version misread a lock link whose owner was renamed (rc=$rc)"
  pass "Bash $version still recognizes a link whose owner directory became a tombstone"
done
[ -n "$seen" ] || fail "no Bash interpreter was found"
