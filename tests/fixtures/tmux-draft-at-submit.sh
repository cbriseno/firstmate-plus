#!/usr/bin/env bash
# Pass through to private tmux, inserting a draft after the first composer read.
if [ "${1:-} ${2:-} ${4:-}" = 'capture-pane -e -t' ] && [ -e "$FM_HOME/inject-draft" ]; then
  screen=$("$FM_TEST_REAL_TMUX" "$@") || exit $?
  if [ ! -e "$FM_HOME/draft-injected" ]; then
    "$FM_TEST_REAL_TMUX" send-keys -t "$5" -l 'operator draft' || exit $?
    for ((tries=0; tries<40; tries++)); do
      "$FM_TEST_REAL_TMUX" capture-pane -p -t "$5" | grep -Fq '› operator draft' && break
      sleep 0.05
    done
    [ "$tries" -lt 40 ] || exit 1
    : > "$FM_HOME/draft-injected"
  elif [[ "$screen" == *'› operator draft'* ]]; then
    : > "$FM_HOME/draft-seen"
    if [ -e "$FM_HOME/hold-claim" ]; then
      for ((tries=0; tries<250; tries++)); do
        [ -e "$FM_HOME/resume-submit" ] && break
        sleep 0.1
      done
      [ "$tries" -lt 250 ] || exit 1
    fi
  fi
  printf '%s\n' "$screen"
  exit 0
fi
exec "$FM_TEST_REAL_TMUX" "$@"
