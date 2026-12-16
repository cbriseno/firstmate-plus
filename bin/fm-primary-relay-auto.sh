#!/usr/bin/env bash
# Automatic context relay of a Firstmate primary at the end of its turn.
# Usage: fm-primary-relay-auto.sh codex   (the native Stop JSON on stdin)
#
# The context-relay-lite extension measures the session's context and, with
# --auto, relays a primary that crossed its threshold from inside that
# primary's own process tree (relay-check refuses any other caller). Only a
# Stop hook runs there, and Firstmate's tracked Stop hooks cannot grow a new
# entry without another hook review, so the asynchronous Stop owner runs this.
# An installation then relays its primary with no global harness hook. On
# 9 Dec the remote host primary, whose machine had none, crossed its threshold at
# 347K tokens and then answered every wake with an empty turn for 80 minutes:
# the due relay only reached it as a tool-call reminder, and it made no calls.
#
# When the harness's own hooks already run relay-check --auto, that hook owns
# the relay, so one Stop never starts two. Without config/relay-lite.json, a
# session lock or the extension this exits at once and leaves no state.
# A blocking result for the still-current lock owner is delivered through the
# durable wake queue. The receipt suppresses repeated notices after a drain.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

case "${1:-}" in
  codex) hooks="${CODEX_HOME:-$HOME/.codex}/hooks.json" ;;
  *) echo 'usage: fm-primary-relay-auto.sh codex' >&2; exit 2 ;;
esac
payload=$(cat)
[ -f "$CONFIG/relay-lite.json" ] && [ -s "$STATE/.lock" ] && [ -n "$payload" ] || exit 0
# Do not initiate another Codex primary during the same protected interval
# in which the Stop owner retains its pending watcher input.
if [ -f "$STATE/.codex-weekly-quota" ]; then
  # shellcheck source=bin/fm-platform-lib.sh
  . "$SCRIPT_DIR/fm-platform-lib.sh"
  # shellcheck source=bin/fm-quota-axi-lib.sh
  . "$SCRIPT_DIR/fm-quota-axi-lib.sh"
  fm_quota_floor_quiet "$STATE" && exit 0
fi
if [ -f "$hooks" ] && jq -e 'any(.hooks.Stop[]?.hooks[]?.command?;
    type == "string" and contains("relay-check") and contains("--auto"))' "$hooks" >/dev/null 2>&1; then
  exit 0
fi
checker=${FM_RELAY_CHECK:-$(command -v relay-check 2>/dev/null || true)}
checker=${checker:-${XDG_DATA_HOME:-$HOME/.local/share}/firstmate-extensions/runtime/context-relay-lite/relay-check}
[ -f "$checker" ] && [ -x "$checker" ] || exit 0

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
IFS= read -r owner < "$STATE/.lock" || exit 0

# A Stop that lands while an earlier one is still relaying would find the
# relay's launch lock busy and record a failed relay for this primary.
lock="$STATE/.primary-relay-auto.lock"
fm_lock_try_acquire "$lock" || exit 0
temporary=
queue_locked=0
cleanup() {
  [ "$queue_locked" -eq 0 ] || fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  [ -z "$temporary" ] || rm -f -- "$temporary"
  fm_lock_release "$lock"
}
trap cleanup EXIT

# Async Stop cannot use the checker's blocking exit as a synchronous hook.
# Keep its message for either the native owner below this call or the watcher.
status=0
# Native Stop supplies its thread in JSON. The transfer verifies the selected
# app-server, the calling ancestry, and this thread before releasing anything.
if [ -n "${FM_CODEX_NATIVE_ENDPOINT:-}" ] && [ -z "${CODEX_THREAD_ID:-}" ]; then
  CODEX_THREAD_ID=$(jq -er 'select(.hook_event_name == "Stop") | .session_id | strings' <<< "$payload") || exit 0
  export CODEX_THREAD_ID
fi
message=$(printf '%s' "$payload" | "$checker" --auto "${FM_PRIMARY_RELAY_BUDGET:-840}" "$FM_HOME" 2>&1) || status=$?
[ "$status" = 2 ] && [ -n "$message" ] || exit 0
fm_pid_descends_from "$$" "$owner" || exit 0
identity=$(fm_pid_identity "$owner") || exit 0
fingerprint=$(printf '%s\n%s\n' "$identity" "$message" | cksum) || exit 1
receipt="$STATE/.primary-relay-auto.notice"
previous=$(cat "$receipt" 2>/dev/null || :)
current="$owner $fingerprint"
[ "$previous" != "$current" ] || exit 0
key="primary-relay-auto:$owner:${fingerprint// /-}"

fm_lock_acquire_wait_max "$FM_WAKE_QUEUE_LOCK" 5 || exit 1
queue_locked=1
IFS= read -r current_owner < "$STATE/.lock" && [ "$current_owner" = "$owner" ] || exit 0
temporary=$(mktemp "$receipt.XXXXXX") || exit 1
printf '%s\n' "$current" > "$temporary" || exit 1
if ! fm_wake_queued_carries_locked check "$key"; then
  fm_wake_append_locked check "$key" "$message" || exit 1
fi
mv -f -- "$temporary" "$receipt"
