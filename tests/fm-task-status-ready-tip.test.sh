#!/usr/bin/env bash
# A status note that names the unintegrated tip of the task's own branch, with
# no primary action open, reminds the worker that the note never reaches
# firstmate.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-task-status-ready-tip)

test_ready_tip_in_a_note_reminds_the_worker() {
  local home=$TMP_ROOT/home project=$TMP_ROOT/project tip err
  mkdir -p "$home/state" "$home/data" "$home/config"
  git init -qb main "$project"
  git -C "$project" -c user.name=Test -c user.email=test@example.invalid commit -q --allow-empty -m base
  git -C "$project" branch fm/t1
  git -C "$project" -c user.name=Test -c user.email=test@example.invalid commit -q --allow-empty -m other
  git -C "$project" checkout -q fm/t1
  git -C "$project" -c user.name=Test -c user.email=test@example.invalid commit -q --allow-empty -m batch
  tip=$(git -C "$project" rev-parse HEAD)
  git -C "$project" checkout -q main
  printf 'kind=ship\nmode=local-only\nproject=%s\nbranch=fm/t1\n' "$project" > "$home/state/t1.meta"
  # Only the reminder on stderr matters here.
  status() { { FM_HOME="$home" bash "$ROOT/bin/fm-task-status.sh" t1 "$@" >/dev/null; } 2>&1; }
  err=$(status working "batch ready at tip ${tip:0:8}, starting the next fix")
  assert_contains "$err" 'never reaches firstmate' 'a ready tip named only in a note was not flagged'
  assert_contains "$err" 'fm-primary-action.sh open t1' 'the reminder does not name the action command'
  err=$(status working 'starting the next fix')
  [ -z "$err" ] || fail "a note without the tip was flagged: $err"
  mkdir -p "$home/state/primary-actions/t1"
  printf 'Integrate %s\n' "$tip" > "$home/state/primary-actions/t1/integrar-lote"
  err=$(status working "batch ready at tip ${tip:0:8}")
  [ -z "$err" ] || fail "a tip with an open action was flagged: $err"
  rm "$home/state/primary-actions/t1/integrar-lote"
  git -C "$project" -c user.name=Test -c user.email=test@example.invalid merge -q --no-edit fm/t1
  err=$(status working "batch ready at tip ${tip:0:8}")
  [ -z "$err" ] || fail "an integrated tip was flagged: $err"
  pass 'a ready tip named only in a status note reminds the worker to open a primary action'
}

test_ready_tip_in_a_note_reminds_the_worker
