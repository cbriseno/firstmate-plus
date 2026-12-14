#!/usr/bin/env bash
# Credentialed Codex activity proof. Uses the REAL fm-spawn launch captured
# through the existing fake-pane fixture, then executes it with the installed
# native Codex in a private tmux server and a disposable CODEX_HOME. Only auth
# is copied; user settings, hooks, trust, servers and conversations are untouched.
# Real prompts cover a long tool, completion, Escape, replacement and API error.
# FM_CODEX_ACTIVITY_NOTIFY_ONLY=1 limits the probe to normal completion plus
# the ledger assertion; the default retains the full activity matrix.
# Refresh docs/verification/runtime-backends.md after upgrading Codex.
# FM_CODEX_PROVIDER_FAILURE_LIVE runs the credential-free private-server
# failure guard. The older credentialed rollout matrix remains opt-in.
set -eu

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
(
  fm_live_gate default-on FM_CODEX_PROVIDER_FAILURE_LIVE codex tmux lsof python3
  TMP_ROOT=$(fm_test_tmproot fm-codex-provider-failure)
  LAB_HOME="$TMP_ROOT/home"
  lab_helper="$ROOT/bin/fm-lab-home.sh"
  "$lab_helper" create "$LAB_HOME" >/dev/null
  TMUX_TMPDIR=$("$lab_helper" tmux-dir "$LAB_HOME")
  export TMUX_TMPDIR
  unset TMUX TMUX_PANE
  # shellcheck disable=SC2329 # EXIT trap owns the private server and its directory.
  cleanup_provider_lab() {
    tmux kill-server 2>/dev/null || true
    "$lab_helper" teardown "$LAB_HOME" || return 1
    fm_test_remove_tree "$TMP_ROOT"
  }
  trap 'cleanup_provider_lab || exit 1' EXIT
  python3 "$ROOT/tests/fixtures/codex-provider-failure-live.py" "$ROOT" "$LAB_HOME"
)
[ "${FM_CODEX_PROVIDER_FAILURE_LIVE:-}" != 1 ] || exit 0
fm_live_gate opt-in FM_CODEX_ACTIVITY_LIVE codex tmux python3

version=$(codex --version 2>/dev/null)
case "$version" in
  'codex-cli 0.166.0') ;;
  'codex-cli 0.169.0')
    [ "${FM_CODEX_ACTIVITY_NOTIFY_ONLY:-0}" = 1 ] \
      || fail "$version: use FM_CODEX_ACTIVITY_NOTIFY_ONLY=1; the tmux fixture cannot submit its follow-up turns on this version"
    ;;
  *) fail "Codex activity guard needs refreshed evidence for $version" ;;
esac
[ "$(uname -s)" = Linux ] || fail "$version: native rollout ownership needs Linux /proc"
TMP_ROOT=$(fm_test_tmproot fm-codex-activity-live)
activity_home="$TMP_ROOT/home"
project="$TMP_ROOT/project"
wt="$TMP_ROOT/wt"
fakebin=$(fm_test_make_spawn_fakebin "$TMP_ROOT/fake")
fm_test_spawn_home "$activity_home" codex
: > "$activity_home/config/fleet-ledger"
fm_test_spawn_brief "$activity_home" activity-proof
fm_git_worktree "$project" "$wt" activity-proof
launchlog="$TMP_ROOT/launch"
FM_FAKE_LAUNCH_LOG="$launchlog" fm_test_run_spawn "$activity_home" "$wt" "$fakebin" \
  activity-proof "$project" --mode local-only --yolo off --model gpt-6.1-sol --effort low \
  > "$TMP_ROOT/spawn-output" 2>&1 || fail "Codex $version: failed to capture real fm-spawn launch"

auth="${CODEX_HOME:-$HOME/.codex}/auth.json"
[ -f "$auth" ] || fail "Codex $version: this private guard needs a readable auth.json; no credential-store changes made"
mkdir -p "$TMP_ROOT/codex"
install -m 600 "$auth" "$TMP_ROOT/codex/auth.json"
FM_ACTIVITY_ROOT="$ROOT" FM_ACTIVITY_LAB="$TMP_ROOT" FM_ACTIVITY_VERSION="$version" \
  python3 "$ROOT/tests/fixtures/codex-activity-live.py"

jq -e -s 'any(.[]; .event == "agent.activity" and .value.source == "codex-notify" and .value.state == "idle")' \
  "$activity_home/state/fleet-ledger.jsonl" >/dev/null \
  || fail 'real Codex worker notify did not publish its accepted completion'
pass 'real Codex launch publishes normal completion with its bound generation'
