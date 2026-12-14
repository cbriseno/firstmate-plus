#!/usr/bin/env bash
# Real tmux transport and bootstrap. The optional Herdr leg uses the lab
# helper exclusively and is limited to preflight on both unsupported routes.
set -eu

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
LAB_HOME_HELPER=${LAB_HOME_HELPER:-"$ROOT/bin/fm-lab-home.sh"}
case "${FM_RED_HERDR_LAB:-}" in
  '') HERDR_LAB_SESSION='' ;;
  *) HERDR_LAB_SESSION=$("$HERDR_LAB_HELPER" name "$FM_RED_HERDR_LAB") ;;
esac
lab=$(mktemp -d "${FM_RED_NATIVE_WORK:-${TMPDIR:-/tmp}}/fm-red-native.XXXXXX")
FM_HOME="$(cd "$lab" && pwd -P)/home"
LAB_TMUX_DIR=''
HERDR_LAB_PROVISIONING=0
cleanup() {
  local rc=$?
  if [ -n "$LAB_TMUX_DIR" ]; then
    TMUX='' TMUX_TMPDIR="$LAB_TMUX_DIR" tmux -L red-native kill-server 2>/dev/null || true
    "$LAB_HOME_HELPER" teardown "$FM_HOME" || rc=1
  fi
  if [ "$HERDR_LAB_PROVISIONING" = 1 ]; then
    "$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION" || rc=1
  fi
  rm -rf -- "$lab"
  exit "$rc"
}
trap cleanup EXIT
"$LAB_HOME_HELPER" create "$FM_HOME" >/dev/null
export FM_HOME
if command -v tmux >/dev/null 2>&1; then
  LAB_TMUX_DIR=$("$LAB_HOME_HELPER" tmux-dir "$FM_HOME")
  export TMUX_TMPDIR="$LAB_TMUX_DIR" TMUX=''
fi
python3 -B "$ROOT/tests/fixtures/fm-red-native.py" "$ROOT" "$FM_HOME"
if [ -n "$HERDR_LAB_SESSION" ]; then
  HERDR_LAB_PROVISIONING=1
  "$HERDR_LAB_HELPER" provision "$HERDR_LAB_SESSION"
  python3 -B "$ROOT/tests/fixtures/fm-red-native.py" "$ROOT" "$FM_HOME" \
    "$HERDR_LAB_HELPER" "$HERDR_LAB_SESSION"
fi
