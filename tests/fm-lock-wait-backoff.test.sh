#!/usr/bin/env bash
# A waiter behind a long lock hold backs off its polling instead of forking a
# sleep every 0.1 s for the whole hold, and still takes the lock once released.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
scratch=$(fm_test_tmproot fm-lock-wait-backoff)
real_sleep=$(command -v sleep)
mkdir -p "$scratch/bin" "$scratch/state"
cat > "$scratch/bin/sleep" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$1" >> "$scratch/pauses"
exec "$real_sleep" "\$@"
EOF
chmod +x "$scratch/bin/sleep"
lock="$scratch/state/.backoff.lock"

# The holder keeps the lock about two seconds, using the real sleep so only the
# waiter's pauses are logged.
bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_try_acquire "$2" || exit 9; : > "$3"; "$4" 2; fm_lock_release "$2"' \
  _ "$ROOT" "$lock" "$scratch/held" "$real_sleep" &
holder=$!
until [ -e "$scratch/held" ]; do
  kill -0 "$holder" 2>/dev/null || fail "the holder could not take the lock"
  "$real_sleep" 0.05
done
PATH="$scratch/bin:$PATH" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_acquire_wait "$2" || exit 8; : > "$3"; fm_lock_release "$2"' \
  _ "$ROOT" "$lock" "$scratch/acquired"
rc=$?
wait "$holder"
[ "$rc" -eq 0 ] && [ -e "$scratch/acquired" ] || fail "the waiter did not take the released lock (rc=$rc)"
pass "a waiter takes the lock once a long hold ends"

pauses=$(tr '\n' ' ' < "$scratch/pauses")
case "$pauses" in
  '0.1 0.2 0.4 0.5 '*) ;;
  *) fail "the waiter did not back off from 0.1 s to 0.5 s: $pauses" ;;
esac
for pause in $pauses; do
  case "$pause" in 0.1|0.2|0.4|0.5) ;; *) fail "the waiter paused outside its bounds: $pauses" ;; esac
done
count=$(wc -l < "$scratch/pauses")
count=${count//[[:space:]]/}
[ "$count" -le 8 ] || fail "the waiter polled $count times during a two-second hold: $pauses"
pass "a waiter behind a long hold backs off to half-second polls ($count polls in two seconds)"

# The bounded wait backs off the same way and still gives up at its deadline.
: > "$scratch/pauses"
rm -f "$scratch/held" "$scratch/acquired"
bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_try_acquire "$2" || exit 9; : > "$3"; "$4" 4; fm_lock_release "$2"' \
  _ "$ROOT" "$lock" "$scratch/held" "$real_sleep" &
holder=$!
until [ -e "$scratch/held" ]; do
  kill -0 "$holder" 2>/dev/null || fail "the holder could not take the lock again"
  "$real_sleep" 0.05
done
PATH="$scratch/bin:$PATH" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_acquire_wait_max "$2" 2 && exit 7; exit 0' _ "$ROOT" "$lock" \
  || fail "the bounded wait took a lock still held past its deadline"
pauses=$(tr '\n' ' ' < "$scratch/pauses")
case "$pauses" in
  '0.1 0.2 0.4 0.5 '*) ;;
  *) fail "the bounded wait did not back off from 0.1 s to 0.5 s: $pauses" ;;
esac
PATH="$scratch/bin:$PATH" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_acquire_wait_max "$2" 30 || exit 8; fm_lock_release "$2"' _ "$ROOT" "$lock" \
  || fail "the bounded wait did not take the lock once released"
wait "$holder"
pass "the bounded wait backs off, gives up at its deadline, and takes a released lock"
