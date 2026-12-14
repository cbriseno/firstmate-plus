#!/usr/bin/env bash
# Behavior tests for the restart that bin/fm-merge-local.sh runs after landing
# local-only work in a project that declares a service in config/restart/<project>.
# The declared commands are stand-ins that write marker files; no real service
# is ever restarted.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

MERGE_LOCAL="$ROOT/bin/fm-merge-local.sh"
TMP_ROOT=$(fm_test_tmproot fm-merge-local-restart)

# Sets HOME_DIR PROJ ID MARK for one case: a project "svc" on main (or, with
# <integration> = yes, on a private "local" branch above main) and a ship
# branch one commit ahead of main, plus the task's meta record.
make_case() {  # <name> <integration: yes|no> [conflict]
  local dir="$TMP_ROOT/$1"
  HOME_DIR="$dir/home"
  PROJ="$dir/projects/svc"
  ID="$1-t1"
  MARK="$dir/marks"
  mkdir -p "$HOME_DIR/data" "$HOME_DIR/state" "$HOME_DIR/config" "$PROJ" "$MARK"
  git -C "$PROJ" init -q -b main
  git -C "$PROJ" config user.name Test
  git -C "$PROJ" config user.email test@example.invalid
  printf 'base\n' > "$PROJ/file"
  git -C "$PROJ" add file
  git -C "$PROJ" commit -qm base
  git -C "$PROJ" checkout -qb "fm/$ID"
  if [ "${3:-}" = conflict ]; then printf 'ship\n' > "$PROJ/file"; else printf 'ship\n' > "$PROJ/ship"; fi
  git -C "$PROJ" add -A
  git -C "$PROJ" commit -qm ship
  git -C "$PROJ" checkout -q main
  if [ "$2" = yes ]; then
    git -C "$PROJ" checkout -qb local
    if [ "${3:-}" = conflict ]; then printf 'private\n' > "$PROJ/file"; else printf 'private\n' > "$PROJ/private"; fi
    git -C "$PROJ" add -A
    git -C "$PROJ" commit -qm private
  fi
  printf 'project=%s\nmode=local-only\nbranch=fm/%s\n' "$PROJ" "$ID" > "$HOME_DIR/state/$ID.meta"
}

declare_restart() {  # <restart command> [<verify command>]
  mkdir -p "$HOME_DIR/config/restart"
  {
    printf 'restart=%s\n' "$1"
    [ -z "${2:-}" ] || printf 'verify=%s\n' "$2"
  } > "$HOME_DIR/config/restart/svc"
}

land() {  # sets OUT and STATUS
  STATUS=0
  OUT=$(FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_RESTART_VERIFY_TRIES=2 FM_RESTART_VERIFY_WAIT=0 "$MERGE_LOCAL" "$ID" 2>&1) || STATUS=$?
}

test_integration_branch_restarts_after_rebase_then_verifies() {
  make_case integration yes
  declare_restart "cat '$PROJ/ship' > '$MARK/restart'" "cat '$MARK/restart' >/dev/null && cat '$PROJ/private' > '$MARK/verify'"
  land
  [ "$STATUS" -eq 0 ] || fail "landing failed: $OUT"
  # The restart saw the rebased checkout (ship and private both present) and ran before verify.
  [ -f "$MARK/restart" ] || fail "the declared restart did not run: $OUT"
  [ -f "$MARK/verify" ] || fail "the declared verify did not run after the restart: $OUT"
  assert_contains "$OUT" "restarted svc" "output did not report the restart"
  assert_contains "$OUT" "verified svc responds" "output did not report the verification"
  pass "fm-merge-local: a declared restart and verify run after the integration branch is rebased"
}

test_default_branch_checkout_restarts() {
  make_case plain no
  declare_restart "touch '$MARK/restart'" "test -f '$MARK/restart'"
  land
  [ "$STATUS" -eq 0 ] || fail "landing failed: $OUT"
  [ -f "$MARK/restart" ] || fail "no restart after a plain fast-forward: $OUT"
  assert_contains "$OUT" "verified svc responds" "output did not report the verification"
  local head receipt
  head=$(git -C "$PROJ" rev-parse HEAD)
  receipt="$HOME_DIR/state/.post-install-continuations/$ID-$head.pending"
  [ "$(cat "$receipt")" = "$ID $head" ] || fail "verified service has no receipt for the landed head"
  # Stop can already have selected work against this receipt before a replay.
  printf '%s %s next\n' "$ID" "$head" > "$receipt"
  land
  [ "$STATUS" -eq 0 ] || fail "landing replay failed: $OUT"
  [ "$(cat "$receipt")" = "$ID $head next" ] || fail "landing replay replaced the selected continuation"
  pass "fm-merge-local: a project without an integration branch restarts after the fast-forward"
}

test_restart_without_verification_keeps_service_unverified() {
  local verify head receipt
  for verify in '' '   '; do
    make_case "restart-only-${#verify}" no
    declare_restart "touch '$MARK/restart'" "$verify"
    land
    [ "$STATUS" -eq 0 ] || fail "landing failed: $OUT"
    [ -f "$MARK/restart" ] || fail "the declared restart did not run: $OUT"
    assert_contains "$OUT" "merged fm/$ID into local main" "the confirmed merge was not reported"
    head=$(git -C "$PROJ" rev-parse HEAD)
    [ "$head" = "$(git -C "$PROJ" rev-parse "fm/$ID")" ] || fail "the task head was not integrated"
    receipt="$HOME_DIR/state/.post-install-continuations/$ID-$head"
    [ ! -e "$receipt.pending" ] ||
      fail "restart without a verification result produced an installation receipt: $OUT"
    [ "$(cat "$receipt.unverified")" = "$ID $head" ] || fail "the unfinished verification was not retained"
    assert_contains "$OUT" "service verification is pending" "output did not identify the missing verification"

    rm -f -- "$HOME_DIR/config/restart/svc"
    land
    [ "$STATUS" -eq 0 ] || fail "landing replay without the declaration failed: $OUT"
    assert_contains "$OUT" "restore $HOME_DIR/config/restart/svc to retry" "the pending service lost its verification requirement"
    [ -f "$receipt.unverified" ] && [ ! -e "$receipt.pending" ] ||
      fail "removing the declaration changed the pending verification"

    declare_restart "touch '$MARK/restart'" "test -f '$MARK/restart' && test -f '$MARK/effect'"
    land
    assert_contains "$OUT" "did not answer its verify command" "the absent effect was not reported"
    [ -f "$receipt.unverified" ] && [ ! -e "$receipt.pending" ] ||
      fail "an unsuccessful verifier promoted the installation"

    touch "$MARK/effect"
    land
    [ "$STATUS" -eq 0 ] || fail "verified retry failed: $OUT"
    assert_contains "$OUT" "verified svc responds" "the effect was not verified for the existing landing"
    [ "$(cat "$receipt.pending")" = "$ID $head" ] && [ ! -e "$receipt.unverified" ] ||
      fail "verified retry did not promote the exact original landing"
    # Simulate the existing continuation consumer retiring a handled receipt.
    rm -f -- "$receipt.pending"
    land
    [ "$STATUS" -eq 0 ] || fail "landing replay after handling failed: $OUT"
    [ ! -e "$receipt.pending" ] && [ ! -e "$receipt.unverified" ] ||
      fail "landing replay recreated a handled receipt"
  done
  pass "fm-merge-local: a restart without a verifier keeps the service effect unverified"
}

test_no_declaration_changes_nothing() {
  make_case none yes
  land
  [ "$STATUS" -eq 0 ] || fail "landing failed: $OUT"
  assert_not_contains "$OUT" "restarted svc" "a project with no declaration was restarted"
  local head
  head=$(git -C "$PROJ" rev-parse main)
  assert_contains "$(cat "$HOME_DIR/state/.wake-queue" 2>/dev/null)" "check: merge landed: $ID local main" \
    "a local landing left no durable outcome for the supervisor"
  [ "$(cat "$HOME_DIR/state/.post-install-continuations/$ID-$head.pending")" = "$ID $head" ] ||
    fail "a verified checkout without a declared service lost its receipt"
  pass "fm-merge-local: a project that declares no restart is left alone"
}

test_failures_warn_without_failing_the_merge() {
  make_case badrestart yes
  declare_restart "exit 7" "touch '$MARK/verify'"
  land
  [ "$STATUS" -eq 0 ] || fail "a failed restart changed the merge result: $OUT"
  assert_contains "$OUT" "restart command failed" "a failed restart was not reported"
  [ ! -f "$MARK/verify" ] || fail "verify ran after a failed restart"
  make_case badverify yes
  declare_restart "touch '$MARK/restart'" "exit 1"
  land
  [ "$STATUS" -eq 0 ] || fail "a failed verify changed the merge result: $OUT"
  assert_contains "$OUT" "did not answer its verify command" "a failed verify was not reported"
  pass "fm-merge-local: a failing restart or verify warns and leaves the merge successful"
}

test_conflicted_rebase_does_not_restart() {
  make_case conflict yes conflict
  declare_restart "touch '$MARK/restart'"
  land
  [ "$STATUS" -eq 3 ] || fail "conflict case did not exit 3: $STATUS $OUT"
  [ ! -f "$MARK/restart" ] || fail "restarted although the integration rebase was aborted"
  pass "fm-merge-local: no restart when the integration rebase conflicts"
}

test_other_landing_keeps_activation_open() { # <preserved id> <backlog> <service receipt>
  local preserved=$1 backlog=$2 receipt=$3 ID="$1-other" pending
  pending=$(cat -- "$receipt") || fail "conflict did not record pending activation"
  git -C "$PROJ" branch "fm/$ID" main
  printf 'project=%s\nmode=local-only\nbranch=fm/%s\n' "$PROJ" "$ID" > "$HOME_DIR/state/$ID.meta"
  land
  [ "$STATUS" -eq 0 ] || fail "ordinary landing failed with another task's pending activation: $OUT"
  tasks-axi show "$preserved" --file "$backlog" | grep -qx '  state: queued' \
    || fail "ordinary landing closed a different task with pending activation"
  assert_equals "$pending" "$(cat -- "$receipt")" "ordinary landing changed another task's activation"
  [ ! -e "$MARK/restart" ] && [ ! -e "$MARK/verify" ] \
    || fail "ordinary landing activated a different task"
}

test_adoption_completes_activation() { # <restart result> <verify result> <expected verifies>
  local preserved backlog queued verify_guard ship receipt
  make_case "adopt-$1-$2" yes conflict
  preserved="$ID"
  ship=$(git -C "$PROJ" rev-parse "fm/$ID")
  receipt="$HOME_DIR/state/.post-install-continuations/$ID-$ship"
  backlog="$HOME_DIR/data/backlog.md"
  tasks-axi add "$preserved" "Preserved delivery" --kind ship --file "$backlog" >/dev/null
  tasks-axi update "$preserved" --body "Preserved work: preserved-branch:fm/$preserved; remaining: Activate service" \
    --file "$backlog" >/dev/null
  queued="tasks-axi show '$preserved' --file '$backlog' | grep -qx '  state: queued'"
  verify_guard="test -s '$MARK/restart' && $queued"
  declare_restart "$queued && grep -qx 'ship and private' file && printf 'restart\\n' >> '$MARK/restart'; exit $1" \
    "$verify_guard && printf 'verify\\n' >> '$MARK/verify'; exit $2"

  land
  [ "$STATUS" -eq 3 ] || fail "conflict did not leave activation pending: $OUT"
  assert_absent "$receipt.pending" "a conflicted installation recorded a Stop continuation"
  assert_equals "$ID $ship" "$(cat -- "$receipt.unverified")" "the interrupted installation lost its revision"
  [ ! -e "$MARK/restart" ] && [ ! -e "$MARK/verify" ] || fail "conflict activated the service"
  tasks-axi show "$preserved" --file "$backlog" | grep -qx '  state: queued' || fail "conflict closed the preserved delivery"
  git -C "$PROJ" switch -qc overlay-ready main
  printf 'ship and private\n' > "$PROJ/file"
  git -C "$PROJ" commit -qam 'Reconcile local overlay'
  git -C "$PROJ" switch -q local
  bash "$ROOT/bin/fm-local-adopt.sh" "$PROJ" overlay-ready >/dev/null || fail "native adoption failed"

  if [ "$1" -eq 0 ] && [ "$2" -eq 0 ]; then
    test_other_landing_keeps_activation_open "$preserved" "$backlog" "$receipt.unverified"
  fi
  land
  [ "$STATUS" -eq 0 ] || fail "adopted overlay did not complete the merge: $OUT"
  [ -f "$MARK/restart" ] || fail "adoption did not resume activation: $OUT"
  assert_equals "1" "$(wc -l < "$MARK/restart" | tr -d ' ')" "adoption must restart exactly once before closure"
  if [ "$3" -ne 0 ]; then
    [ -f "$MARK/verify" ] || fail "activation did not verify before closure"
    assert_equals "$3" "$(wc -l < "$MARK/verify" | tr -d ' ')" "verification must preserve its retry contract"
  else
    [ ! -e "$MARK/verify" ] || fail "verification followed a failed restart"
  fi
  if [ "$1" -ne 0 ]; then
    assert_contains "$OUT" "restart command failed" "restart failure must still warn"
  elif [ "$2" -ne 0 ]; then
    assert_contains "$OUT" "did not answer its verify command" "verification failure must still warn"
  else
    assert_contains "$OUT" "verified svc responds" "successful verification must still be reported"
    assert_equals "$ID $ship" "$(cat -- "$receipt.pending")" "verified adoption did not record the Stop continuation"
    mv "$receipt.pending" "$MARK/consumed-continuation" || fail "could not simulate consumption of the continuation"
  fi
  assert_absent "$receipt.pending" "a failed activation recorded a Stop continuation"
  if [ "$1" -ne 0 ] || [ "$2" -ne 0 ]; then
    assert_equals "$ID $ship" "$(cat -- "$receipt.unverified")" "failed verification lost the retry receipt"
    tasks-axi show "$preserved" --file "$backlog" | grep -qx '  state: queued' || fail "verification failure closed the preserved delivery"
    pass "fm-merge-local: failed activation keeps the adopted delivery open (restart=$1 verify=$2)"
    return
  fi
  assert_absent "$receipt.unverified" "verified activation retained a retry receipt"
  tasks-axi show "$preserved" --file "$backlog" | grep -qx '  state: done' || fail "activation did not close the preserved delivery"

  land
  [ "$STATUS" -eq 0 ] || fail "completed activation did not allow a no-op retry: $OUT"
  assert_absent "$receipt.pending" "retry recorded the Stop continuation again"
  assert_equals "1" "$(wc -l < "$MARK/restart" | tr -d ' ')" "retry repeated the activation"
  if [ "$3" -ne 0 ]; then
    assert_equals "$3" "$(wc -l < "$MARK/verify" | tr -d ' ')" "retry repeated verification"
  else
    [ ! -e "$MARK/verify" ] || fail "retry verified a failed restart"
  fi
  pass "fm-merge-local: adopted overlay activates before closure and retries are inert (restart=$1 verify=$2)"
}

test_integration_branch_restarts_after_rebase_then_verifies
test_default_branch_checkout_restarts
test_restart_without_verification_keeps_service_unverified
test_no_declaration_changes_nothing
test_failures_warn_without_failing_the_merge
test_conflicted_rebase_does_not_restart
test_adoption_completes_activation 0 0 1
test_adoption_completes_activation 7 0 0
test_adoption_completes_activation 0 1 2
