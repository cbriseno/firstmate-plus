#!/usr/bin/env bash
# Resolve the current lock owner to a backend endpoint, including after a relay.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
T=$(fm_test_tmproot fm-overseer-primary)
mkdir -p "$T/bin" "$T/fake" "$T/home/state"
for item in "$ROOT"/bin/*; do
  name=${item##*/}
  case "$name" in fm-send.sh|fm-overseer-primary.sh) continue ;; esac
  ln -s "$item" "$T/bin/$name"
done
cp "$ROOT/bin/fm-overseer-primary.sh" "$T/bin/fm-overseer-primary.sh"
cat > "$T/bin/fm-send.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$FM_TEST_CAPTURE"
STUB
cat > "$T/fake/tmux" <<'STUB'
#!/usr/bin/env bash
cat "$FM_TEST_PANES"
STUB
cat > "$T/fake/ps" <<'STUB'
#!/usr/bin/env bash
case "$2" in
  comm=) printf '/Applications/codex\n' ;;
  args=) printf '/Applications/codex\n' ;;
  stat=) printf 'S\n' ;;
  ppid=) case "$4" in "$FM_TEST_PID1") echo 701 ;; "$FM_TEST_PID2") echo 702 ;; *) echo 1 ;; esac ;;
  *) exit 1 ;;
esac
STUB
cat > "$T/fake/herdr" <<'STUB'
#!/usr/bin/env bash
case "$2" in
  list) printf '%s\n' '{"result":{"panes":[{"pane_id":"p1"},{"pane_id":"p2"}]}}' ;;
  process-info)
    case "$4" in p1) n=701 ;; p2) n=702 ;; *) exit 1 ;; esac
    printf '{"result":{"process_info":{"pane_id":"%s","shell_pid":%s}}}\n' "$4" "$n" ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$T/bin/fm-send.sh" "$T/fake/tmux" "$T/fake/ps" "$T/fake/herdr"
sleep 300 & pid1=$!
sleep 300 & pid2=$!
cleanup_primary_test() { kill "$pid1" "$pid2" 2>/dev/null || :; wait "$pid1" "$pid2" 2>/dev/null || :; fm_test_cleanup; }
trap cleanup_primary_test EXIT
export FM_TEST_PID1=$pid1 FM_TEST_PID2=$pid2 FM_TEST_CAPTURE="$T/sent" FM_TEST_PANES="$T/panes"
export FM_HOME="$T/home" FM_BACKEND=tmux PATH="$T/fake:$PATH"
printf '%%1 session:0.0 701\n%%2 session:1.0 702\n' > "$FM_TEST_PANES"
printf '%s\n' "$pid1" > "$FM_HOME/state/.lock"
[ "$(bash "$T/bin/fm-overseer-primary.sh" --locate)" = 'tmux %1' ] || fail 'wrong first primary endpoint'
printf '%s\n' "$pid2" > "$FM_HOME/state/.lock"
[ "$(bash "$T/bin/fm-overseer-primary.sh" --locate)" = 'tmux %2' ] || fail 'relay still resolved the old primary'
[ "$(FM_BACKEND=herdr HERDR_SESSION=lab bash "$T/bin/fm-overseer-primary.sh" --locate)" = 'herdr lab:p2' ] || fail 'locate did not print the primary endpoint'
[ "$(FM_BACKEND=herdr HERDR_SESSION=lab bash "$T/bin/fm-overseer-primary.sh" --locate "$pid1")" = 'herdr lab:p1' ] || fail 'locate did not resolve the endpoint of a given process'
printf '999999999\n' > "$FM_HOME/state/.lock"
if bash "$T/bin/fm-overseer-primary.sh" --locate >/dev/null 2>&1; then fail 'dead lock was accepted'; fi
printf '%s\n' "$pid1" > "$FM_HOME/state/.lock"
rc=0
bash "$T/bin/fm-overseer-primary.sh" 'continue the task' >/dev/null 2>&1 || rc=$?
expect_code 2 "$rc" 'an instruction argument must be refused'
rc=0
bash "$T/bin/fm-overseer-primary.sh" --locate not-a-pid >/dev/null 2>&1 || rc=$?
expect_code 2 "$rc" 'a non-numeric process id must be refused'
[ ! -e "$FM_TEST_CAPTURE" ] || fail 'the locator sent text to a session'
pass 'resolves each live lock owner on both backends with a macOS-shaped process fixture, refuses a dead owner, and never sends'

test_private_locate() (
  local socket i pane want command
  export PATH="${PATH#"$T/fake:"}" FM_HOME="$T/live"
  export FM_STATE_OVERRIDE="$FM_HOME/state" FM_CONFIG_OVERRIDE="$FM_HOME/config" FM_ROOT_OVERRIDE="$FM_HOME"
  unset TMUX TMUX_PANE FM_PRIMARY_SESSION_ID
  "$ROOT/bin/fm-lab-home.sh" create "$FM_HOME" >/dev/null || fail 'create private primary home'
  socket=$("$ROOT/bin/fm-lab-home.sh" tmux-dir "$FM_HOME") || fail 'create private tmux directory'
  export TMUX_TMPDIR="$socket"
  trap 'tmux kill-server >/dev/null 2>&1 || true; "$ROOT/bin/fm-lab-home.sh" teardown "$FM_HOME"' EXIT
  [ -L "$T/codex" ] || ln -s "$BASH" "$T/codex"
  cat > "$T/primary" <<'PRIMARY'
printf '%s\n' "$$" > "$FM_STATE_OVERRIDE/.lock"
IFS= read -r line
PRIMARY
  printf -v command 'exec %q %q' "$T/codex" "$T/primary"
  tmux -f /dev/null new-session -d -s private -x 120 -y 24 "$command" || fail 'start private primary'
  for ((i=0; i<100; i++)); do
    [ -s "$FM_STATE_OVERRIDE/.lock" ] && break
    sleep 0.1
  done
  pane=$(tmux display-message -p -t private '#{pane_id}') || fail 'read private pane id'
  want="tmux $pane"
  [ "$(bash "$ROOT/bin/fm-overseer-primary.sh" --locate)" = "$want" ] || fail 'locate did not resolve the private primary pane'
  [ "$(bash "$ROOT/bin/fm-overseer-primary.sh" --locate "$(cat "$FM_STATE_OVERRIDE/.lock")")" = "$want" ] \
    || fail 'locate did not resolve the private pane from its process'
  pass 'private terminal: locate resolves the live primary pane from its lock owner'
)

if command -v tmux >/dev/null 2>&1; then
  (test_private_locate) || exit $?
fi
