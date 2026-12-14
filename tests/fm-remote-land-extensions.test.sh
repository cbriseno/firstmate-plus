#!/usr/bin/env bash
# The primary's Extensions checkout follows the code root to a remote route.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-remote-land-extensions)

commit() {  # <repo> <message>
  git -C "$1" -c user.name=Test -c user.email=test@example.invalid commit -q --allow-empty -m "$2"
}

test_remote_route_receives_the_extensions_checkout() {
  local dir=$TMP_ROOT/route primary remote host_root ext remote_ext fake tip head out contacts
  primary=$dir/primary remote=$dir/remote host_root=$dir/root ext=$dir/ext remote_ext=$dir/remote-ext
  fake=$dir/ssh
  mkdir -p "$primary/state" "$primary/data" "$primary/config" "$remote/config"
  git -C "$primary" init -q -b main && commit "$primary" 'Primary'
  git clone -q "$primary" "$host_root"
  git init -q -b local "$ext" && commit "$ext" 'Extensions release'
  git clone -q -b local "$ext" "$remote_ext"
  commit "$ext" 'Relay fix'
  head=$(git -C "$ext" rev-parse HEAD)
  printf '%s\n' "$ext" > "$primary/config/extensions-source"
  printf '%s\n' "$remote_ext" > "$remote/config/extensions-source"
  printf '%s\n' "- mobile - remote route (host: remote-mac; root: $host_root; home: $remote; scope: delivery; projects: none; added 2026-11-24)" \
    > "$primary/data/secondmates.md"
  # The code root is already current, so only the Extensions checkout moves.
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
case "$2" in
  'git-receive-pack '*|'bash -s -- '*) exec bash -c "$2" ;;
  *) exit 92 ;;
esac
SH
  chmod +x "$fake"
  export FM_HOME="$primary" FM_ROOT_OVERRIDE="$primary" FM_SSH_BIN="$fake" LAND_CONTACT="$dir/contact"
  out=$(bash "$ROOT/bin/fm-remote-land.sh" --sync 2>&1) || fail "sync failed: $out"
  [ "$(git -C "$remote_ext" rev-parse HEAD)" = "$head" ] || fail 'the remote Extensions checkout stayed behind'
  [ "$(< "$primary/state/.remote-extensions-mobile")" = "mobile:$head" ] || fail 'the delivered head has no receipt'
  contacts=$(wc -l < "$dir/contact")
  bash "$ROOT/bin/fm-remote-land.sh" --sync >/dev/null 2>&1 || fail 'a current route failed to sync'
  [ "$(wc -l < "$dir/contact")" = "$contacts" ] || fail 'a delivered head was sent again'
  # A rewritten primary history still reaches a checkout already at its head:
  # the transfer ref moves, and the fast-forward has nothing to do.
  git -C "$ext" reset -q --hard HEAD~1 && commit "$ext" 'Rewritten fix'
  head=$(git -C "$ext" rev-parse HEAD)
  git -C "$remote_ext" fetch -q "$ext" "$head" && git -C "$remote_ext" reset -q --hard "$head"
  out=$(bash "$ROOT/bin/fm-remote-land.sh" --sync 2>&1) || fail "a rewritten Extensions history broke the route sync: $out"
  [ "$(< "$primary/state/.remote-extensions-mobile")" = "mobile:$head" ] \
    || fail "a rewritten history that the remote checkout already holds was never recorded: $out"
  # A diverged remote checkout keeps its work, gets no delivery receipt, and is
  # not asked again within the hour.
  commit "$remote_ext" 'Remote-only work'
  commit "$ext" 'Another fix'
  out=$(bash "$ROOT/bin/fm-remote-land.sh" --sync 2>&1) || fail "a refused Extensions update broke the route sync: $out"
  assert_contains "$out" 'Extensions checkout did not reach remote route mobile' 'a refused update was silent'
  [ "$(git -C "$remote_ext" log -1 --format=%s)" = 'Remote-only work' ] || fail 'the remote checkout lost its work'
  head=$(git -C "$ext" rev-parse HEAD)
  [ "$(< "$primary/state/.remote-extensions-mobile")" = "mobile:$head:refused" ] || fail 'a refused update was recorded as delivered'
  contacts=$(wc -l < "$dir/contact")
  bash "$ROOT/bin/fm-remote-land.sh" --sync >/dev/null 2>&1 || fail 'a route with a refused Extensions head failed to sync'
  [ "$(wc -l < "$dir/contact")" = "$contacts" ] || fail 'a refused Extensions head was sent again within the hour'
  # After the hour the route is asked again.
  touch -t 202001010000 "$primary/state/.remote-extensions-mobile"
  # A remote home without the setting is left alone and not asked every tick.
  rm "$remote/config/extensions-source"
  bash "$ROOT/bin/fm-remote-land.sh" --sync >/dev/null 2>&1 || fail 'a remote without Extensions failed to sync'
  head=$(git -C "$ext" rev-parse HEAD)
  [ "$(< "$primary/state/.remote-extensions-mobile")" = "mobile:$head:none" ] || fail 'the absent setting was not recorded'
  contacts=$(wc -l < "$dir/contact")
  bash "$ROOT/bin/fm-remote-land.sh" --sync >/dev/null 2>&1 || fail 'a remote without Extensions failed to sync again'
  [ "$(wc -l < "$dir/contact")" = "$contacts" ] || fail 'a home without Extensions was asked again within the hour'
  pass 'a remote route receives the primary Extensions checkout and keeps diverged work'
}

if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
  exit $?
fi
test_remote_route_receives_the_extensions_checkout
