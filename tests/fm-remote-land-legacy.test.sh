#!/usr/bin/env bash
# A remote-land tick stops re-reading legacy deliveries that can never land on
# their own: one the primary already contains, and a closed one that only a
# reviewed head can land.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-remote-land-legacy)

test_tick_settles_legacy_deliveries() {
  local dir=$TMP_ROOT/legacy primary remote host_root fake contained missing tip contacts
  primary=$dir/primary remote=$dir/remote host_root=$dir/root fake=$dir/ssh
  mkdir -p "$primary/state" "$primary/data" "$primary/config" "$remote/state"
  git -C "$primary" init -q -b main
  git -C "$primary" -c user.name=Test -c user.email=test@example.invalid commit -q --allow-empty -m 'Legacy delivery'
  contained=$(git -C "$primary" rev-parse HEAD)
  # The transport runs only tracked executables of the primary's code root.
  mkdir -p "$primary/bin" && cp "$ROOT/bin/fm-remote-file.sh" "$primary/bin/"
  git -C "$primary" add bin
  git -C "$primary" -c user.name=Test -c user.email=test@example.invalid commit -q -m 'Primary'
  git clone -q "$primary" "$host_root"
  missing=0123456789abcdef0123456789abcdef01234567
  printf '%s\n' "- firstmate [local-only +yolo] - project" > "$primary/data/projects.md"
  printf '%s\n' "- mobile - remote route (host: remote-mac; root: $host_root; home: $remote; scope: delivery; projects: none; added 2026-11-24)" \
    > "$primary/data/secondmates.md"
  printf 'kind=secondmate\nbackend=remote\nwindow=remote:mobile\nendpoint_task_id=mobile\nhome=%s\nremote_host=remote-mac\nremote_root=%s\n' \
    "$remote" "$host_root" > "$primary/state/mobile.meta"
  {
    printf 'done [key=child-outcome-landed-task-done-aabbccdd] [at=1]: child landed-task done: ready in branch fm/landed-task mode=local-only yolo=on head=%s\n' "$contained"
    printf 'done [key=child-outcome-closed-task-done-bbccddee] [at=2]: child closed-task done: ready in branch fm/closed-task mode=local-only yolo=on head=%s\n' "$missing"
  } > "$primary/state/mobile.status"
  # The code root is current, so the tick reaches only the deliveries.
  tip=$(git -C "$primary" rev-parse main)
  printf 'root+home:%s\n' "$tip" > "$primary/state/.remote-main-mobile"
  touch -t 203001010000 "$primary/state/.remote-main-mobile"
  cat > "$fake" <<'SH'
#!/usr/bin/env bash
set -eu
while [ "${1:-}" = -o ]; do shift 2; done
[ "${1:-}" != -- ] || shift
[ "$1" = remote-mac ] || exit 91
printf 'contact %s\n' "$2" >> "$LAND_CONTACT"
# Every remote record of these closed tasks is gone.
[ "$2" = fm-remote-entrypoint.sh ] && exit 3
exit 92
SH
  chmod +x "$fake"
  export FM_HOME="$primary" FM_ROOT_OVERRIDE="$primary" FM_SSH_BIN="$fake" LAND_CONTACT="$dir/contact"
  : > "$dir/contact"
  bash "$ROOT/bin/fm-remote-land.sh" --tick >/dev/null 2>&1 || fail 'the first tick failed'
  [ "$(cat "$primary/state/.remote-land-mobile-child-outcome-landed-task-done-aabbccdd" 2>/dev/null)" = sent ] \
    || fail 'a legacy delivery already on main was not settled as sent'
  [ "$(cat "$primary/state/.remote-land-mobile-child-outcome-closed-task-done-bbccddee" 2>/dev/null)" = closed-legacy ] \
    || fail 'a closed legacy delivery was not marked for review'
  contacts=$(wc -l < "$dir/contact")
  bash "$ROOT/bin/fm-remote-land.sh" --tick >/dev/null 2>&1 || fail 'the second tick failed'
  bash "$ROOT/bin/fm-remote-land.sh" --tick >/dev/null 2>&1 || fail 'the third tick failed'
  [ "$(wc -l < "$dir/contact")" = "$contacts" ] \
    || fail "later ticks re-read legacy deliveries over ssh: $(sort "$dir/contact" | uniq -c)"
  pass 'a remote-land tick settles legacy deliveries instead of re-reading them every tick'
}

test_tick_settles_legacy_deliveries
