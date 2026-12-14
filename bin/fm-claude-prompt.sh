#!/usr/bin/env bash
# shellcheck source=bin/fm-hook-checkout-lib.sh # A conflicted task checkout stands down first.
. "${BASH_SOURCE[0]%/*}/fm-hook-checkout-lib.sh" 2>/dev/null && fm_hook_conflicted_task_checkout && exit 0
# UserPromptSubmit: consume a proven routine completion before starting a turn.
# The completion classifier reads the Claude hook payload on stdin.
set -u
SCRIPT_DIR=${BASH_SOURCE[0]%/*}
[ "$SCRIPT_DIR" != "${BASH_SOURCE[0]}" ] || SCRIPT_DIR=.
SCRIPT_DIR="$(cd "${SCRIPT_DIR:-/}" && pwd)"
IFS= read -r -d '' payload || :
# Only a prompt that is a task notification can be a routine completion. Its
# tag is spelled out or written with a unicode escape, so a payload holding
# neither skips the classifier.
case "$payload" in
  *task-notification*|*'\u'*) completion=$(python3 -I "$SCRIPT_DIR/fm-claude-wake-completion.py" "$SCRIPT_DIR/fm-wake-drain.sh" <<< "$payload") || completion='' ;;
  *) completion='' ;;
esac
if [ "$completion" = quiet ]; then
  echo "Firstmate recorded the routine wake command's completion." >&2
  exit 2
fi
exec "$SCRIPT_DIR/fm-question-turn-reset.sh" <<< "$payload"
