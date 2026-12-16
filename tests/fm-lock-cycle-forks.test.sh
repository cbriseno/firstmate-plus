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

# Hand off to a real child that stays alive throughout. Only its reported
# birth changes. Simulate both Linux procfs and the stock macOS ps surface.
test_lock_owner_birth() (
  local platform=$1 dir="$scratch/birth-$1" lock self live
  mkdir -p "$dir/bin" "$dir/state" "$dir/proc/sys/kernel/random"
  export FM_STATE_OVERRIDE="$dir/state" FM_PROC_ROOT_OVERRIDE="$dir/proc" PATH="$dir/bin:$PATH"
  export FM_TEST_LOCK_FIXTURE="$dir"
  # shellcheck source=/dev/null # The library has its own lint target.
  . "$ROOT/bin/fm-wake-lib.sh"
  fm_current_pid self || fail 'cannot identify the fixture process'
  sleep 90 &
  live=$!
  trap 'kill "$live" 2>/dev/null || :; wait "$live" 2>/dev/null || :' EXIT
  lock=$(fm_meta_lock_path "$FM_STATE_OVERRIDE/demo.meta") || fail 'cannot resolve the metadata lock'
  export FM_TEST_OCCUPANT=$live
  printf 'btime 1100000000\n' > "$dir/proc/stat"
  printf '12345678-1234-1234-1234-123456789abc\n' > "$dir/proc/sys/kernel/random/boot_id"
  cat > "$dir/bin/ps" <<'PS'
#!/bin/sh
case "$*" in
  '-o stat= -p '*) printf 'S\n' ;;
  '-p '*' -o pid= -o stat= -o lstart=')
    [ "$LC_ALL" = C ] && [ "$TZ" = UTC0 ] || exit 1
    if [ "$2" = "$FM_TEST_OCCUPANT" ]; then
      if [ -d "$FM_TEST_LOCK_FIXTURE/state/.meta-demo.lock.steal" ] && [ -e "$FM_TEST_LOCK_FIXTURE/race" ]; then
        rm -f "$FM_TEST_LOCK_FIXTURE/race" "$FM_TEST_LOCK_FIXTURE/state/.meta-demo.lock"
        ln -s "$FM_TEST_LOCK_FIXTURE/successor" "$FM_TEST_LOCK_FIXTURE/state/.meta-demo.lock"
      fi
      printf '%s S ' "$2"
      cat "$FM_TEST_LOCK_FIXTURE/start"
    else
      printf '%s S Mon Jan  1 00:00:01 2001\n' "$2"
    fi ;;
  *) exit 1 ;;
esac
PS
  chmod +x "$dir/bin/ps"
  set_birth() {
    if [ "$platform" = proc ]; then
      mkdir -p "$dir/proc/$live"
      printf '%s (agent ) with spaces) S 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 %s 20\n' \
        "$live" "$1" > "$dir/proc/$live/stat"
    else
      printf 'Mon Jan  1 00:00:%s 2001\n' "$1" > "$dir/start"
    fi
  }
  set_birth 11
  fm_lock_try_acquire "$lock" || fail 'cannot take fixture lock'
  fm_lock_handoff "$lock" "$self" "$live" || fail 'cannot transfer fixture lock'
  fm_lock_release "$lock"
  [ "$(cat "$lock/pid")" = "$live" ] || fail 'old owner released the new hold'
  fm_lock_try_acquire "$lock" && fail 'live owner lost its lock'
  set_birth invalid
  fm_lock_try_acquire "$lock" && fail 'unreadable birth authorized a takeover'
  set_birth 12
  mv "$lock/pid-birth.$live" "$dir/original" || fail 'handoff did not publish the successor identity'
  printf 'damaged\n' > "$lock/pid-birth.$live"
  fm_lock_try_acquire "$lock" && fail 'damaged identity authorized a takeover'
  mv "$dir/original" "$lock/pid-birth.$live"
  fm_lock_try_acquire "$lock" || fail "$platform: a reused pid blocked the metadata lock"
  [ "$FM_LOCK_RECOVERED_PID" = "$live" ] || fail 'recovery lost the reused PID'
  kill -0 "$live" || fail 'recovery disturbed the reused PID'
  fm_lock_release "$lock"
  mkdir "$lock"
  printf 'invalid\000record\n' > "$lock/pid"
  touch -t 200001010000 "$lock"
  fm_lock_try_acquire "$lock" && fail 'an unreadable PID was treated as a missing PID'
  rm "$lock/pid"
  ln -s "$dir/missing" "$lock/pid"
  touch -t 200001010000 "$lock"
  fm_lock_try_acquire "$lock" && fail 'a broken PID symlink was mistaken for an abandoned claim'
  rm "$lock/pid"
  printf '%s\n' "$live" > "$lock/pid"
  fm_lock_try_acquire "$lock" && fail 'recent legacy owner was stolen'
  touch -t 200001010000 "$lock/pid"
  fm_lock_try_acquire "$lock" || fail 'clearly newer process blocked a legacy lock'
  fm_lock_release "$lock"
  if [ "$platform" = ps ]; then
    fm_lock_try_acquire "$lock" || fail 'cannot take race fixture'
    fm_lock_handoff "$lock" "$self" "$live" || fail 'cannot transfer race fixture'
    mkdir "$dir/successor"
    printf '%s\n' "$live" > "$dir/successor/pid"
    : > "$dir/race"
    set_birth 13
    fm_lock_try_acquire "$lock" && fail 'reclaim crossed a concurrent handoff'
    [ ! -e "$dir/race" ] || fail 'fixture did not replace the owner during recheck'
    [ "$lock" -ef "$dir/successor" ] || fail 'reclaim removed the successor'
  fi
  kill -0 "$live" || fail 'the unrelated occupant was signaled'
  pass "$platform: lock recovery binds process birth, preserves uncertainty and handles legacy PIDs"
)
test_lock_owner_birth proc || exit $?
test_lock_owner_birth ps || exit $?
