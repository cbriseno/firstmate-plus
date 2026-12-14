#!/usr/bin/env bash
# tests/fm-install-followup.test.sh - bin/fm-install-followup.sh carries a
# captain's request from a project into the linked local installation its
# registry entry names (install=<project>). tests/fm-backlog-atomicity.test.sh
# pins the dispatch and teardown halves through the real spawn and teardown;
# this file pins what those callers do not reach:
#   1. brief scaffolds the follow-up through the real bin/fm-brief.sh with both
#      Task subsections filled - the original captain intent verbatim, where it
#      landed, and the integration spec - in the installation's registered mode,
#      and prints the spawn command with that installation's yolo.
#   2. brief refuses a registered no-mistakes-prod-only installation without
#      --mode, because that surface classification belongs to intake.
#   3. landed --discarded says the follow-up has nothing new to bring.
#   4. A hand-edited backlog is handed the add command instead of a filed row.
#   5. An unlinked project is a silent no-op for every subcommand.
#   6. The operator handoff retains the first rejected receipt and resumes once.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

unset TASKS_AXI_BACKEND || :
FOLLOWUP="$ROOT/bin/fm-install-followup.sh"
TMP_ROOT=$(fm_test_tmproot fm-install-followup)
cd "$TMP_ROOT" || exit 1

command -v tasks-axi >/dev/null 2>&1 || {
  printf 'ok - skipped (tasks-axi is not installed; the follow-up is a tasks-axi row)\n'
  exit 0
}

make_home() {  # <name> -> home dir with a linked registry and a landed task t1
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/data" "$home/config" "$home/state" "$home/projects/fork/.git"
  printf '%s\n' 'backend = "markdown"' '' '[markdown]' 'path = "data/backlog.md"' > "$home/.tasks.toml"
  printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' > "$home/data/backlog.md"
  cat > "$home/data/projects.md" <<'EOF'
- fork [no-mistakes-prod-only +yolo install=private] - a public fork (added 2026-01-01)
- private [local-only +yolo] - the captain's private installation (added 2026-01-01)
- deck [direct-PR install=deck-private] - a fork whose installation is itself a policy (added 2026-01-01)
- deck-private [no-mistakes-prod-only] - an installation registered as a policy (added 2026-01-01)
- plain [direct-PR] - a project with no installation (added 2026-01-01)
EOF
  mkdir -p "$home/data/t1"
  cat > "$home/data/t1/brief.md" <<'EOF'
# Task
## Captain's intent
si yo lo pedi es porque lo necesito: make the widget work in my local setup

## Firstmate spec
Add the widget.

# Definition of done
Delivery contract: mode=direct-PR
EOF
  (cd "$home" && tasks-axi add t1 "the widget" --kind ship --repo fork --file data/backlog.md >/dev/null \
    && tasks-axi start t1 --file data/backlog.md >/dev/null \
    && tasks-axi 'done' t1 --pr https://github.com/o/fork/pull/7 --file data/backlog.md >/dev/null) \
    || fail "could not seed the landed task"
  printf '%s\n' "$home"
}

run_followup() {  # <home> <args...>
  local home=$1
  shift
  FM_HOME="$home" FM_ROOT_OVERRIDE="$home" "$FOLLOWUP" "$@"
}

test_brief_carries_the_intent_into_the_installation() {
  local home out brief intent spec
  home=$(make_home brief)
  out=$(run_followup "$home" brief t1 fork 2>&1) || fail "brief failed: $out"
  brief="$home/data/t1-install/brief.md"
  [ -f "$brief" ] || fail "brief wrote no follow-up brief"
  assert_grep "Delivery contract: mode=local-only" "$brief" "the follow-up does not ship in the installation's registered mode"
  if grep -qxF '{TASK}' "$brief" || grep -qxF '{FIRSTMATE_SPEC}' "$brief"; then
    fail "the follow-up brief kept a scaffold placeholder"
  fi
  intent=$(sed -n "/^## Captain's intent$/,/^## Firstmate spec$/p" "$brief")
  assert_contains "$intent" "si yo lo pedi es porque lo necesito: make the widget work in my local setup" \
    "the original captain intent was not carried verbatim"
  assert_contains "$intent" "landed first in fork as https://github.com/o/fork/pull/7" "the intent does not say where it landed"
  assert_contains "$intent" "works in this linked local installation, private" "the intent does not say it must work in the installation"
  spec=$(sed -n "/^## Firstmate spec$/,/^# /p" "$brief")
  assert_contains "$spec" "into private, the local installation fork is linked to" "the spec does not name the integration"
  assert_contains "$spec" "$home/projects/fork" "the spec does not point at the clone holding the landed work"
  assert_contains "$spec" "run this project's affected local checks" "the spec does not require local checks"
  assert_contains "$out" "next: bin/fm-spawn.sh t1-install <private project directory> --mode local-only --yolo on" \
    "brief did not print the spawn command with the installation's posture"
  pass "fm-install-followup: brief carries the captain intent, the landing, and the integration spec into the installation's mode"
}

test_brief_needs_a_mode_for_a_policy_installation() {
  local home out rc=0
  home=$(make_home policy)
  (cd "$home" && tasks-axi add t2 "deck" --kind ship --repo deck --file data/backlog.md >/dev/null)
  mkdir -p "$home/data/t2"
  cp "$home/data/t1/brief.md" "$home/data/t2/brief.md"
  out=$(run_followup "$home" brief t2 deck 2>&1) || rc=$?
  expect_code 2 "$rc" "a policy installation must need --mode"
  assert_contains "$out" "pass --mode" "the refusal does not say how to proceed"
  [ ! -e "$home/data/t2-install/brief.md" ] || fail "a refused brief still wrote a follow-up brief"
  out=$(run_followup "$home" brief t2 deck --mode direct-PR 2>&1) || fail "brief with --mode failed: $out"
  assert_grep "Delivery contract: mode=direct-PR" "$home/data/t2-install/brief.md" "--mode was not honored"
  pass "fm-install-followup: brief needs --mode for an installation registered as a policy, then honors it"
}

test_discarded_landing_has_nothing_to_bring() {
  local home out
  home=$(make_home discarded)
  run_followup "$home" ensure t1 fork >/dev/null || fail "ensure failed"
  out=$(run_followup "$home" landed t1 fork --discarded 2>&1) || fail "landed --discarded failed: $out"
  assert_contains "$out" "t1-install has nothing new to bring" "a discarded landing still reads as ready to install"
  assert_not_contains "$out" "is ready now" "a discarded landing asked for a dispatch"
  pass "fm-install-followup: a discarded landing says its follow-up has nothing new to bring"
}

test_hand_edited_backlog_gets_the_add_command() {
  local home out
  home=$(make_home manual)
  printf '%s\n' manual > "$home/config/backlog-backend"
  out=$(run_followup "$home" ensure t1 fork 2>&1) || fail "ensure failed on a hand-edited backlog: $out"
  assert_contains "$out" "queue t1-install ('Install t1 into private', repo private) blocked by t1 yourself" \
    "a hand-edited backlog was not told what to file"
  assert_not_contains "$(cat "$home/data/backlog.md")" "t1-install" "a hand-edited backlog was written"
  pass "fm-install-followup: a hand-edited backlog is handed the add command rather than written"
}

test_unlinked_project_is_a_no_op() {
  local home sub out
  home=$(make_home unlinked)
  for sub in ensure landed; do
    out=$(run_followup "$home" "$sub" t1 plain 2>&1) || fail "$sub failed for an unlinked project: $out"
    [ -z "$out" ] || fail "$sub spoke for an unlinked project: $out"
  done
  out=$(run_followup "$home" brief t1 plain 2>&1) || fail "brief failed for an unlinked project: $out"
  [ -z "$out" ] && [ ! -e "$home/data/t1-install" ] || fail "brief scaffolded a follow-up for an unlinked project"
  [ -z "$(cd "$home" && tasks-axi show t1-install --file data/backlog.md 2>/dev/null | sed -n 's/^  state: *//p')" ] \
    || fail "an unlinked project got a follow-up row"
  pass "fm-install-followup: an unlinked project is a silent no-op for every subcommand"
}

test_preserves_first_installation_rejection() (
  local home checkout installed reviewed identity first rc primary note note_id continuation
  local hold="$ROOT/bin/fm-captain-hold.sh" tasks="$ROOT/bin/fm-tasks-axi.sh"
  local inbox="$ROOT/bin/fm-inbox.sh"
  home=$(make_home rejection)
  export FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$home/state"
  export FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config"
  export LAVISH_AXI_STATE_DIR="$home/lavish"
  checkout="$home/install"
  git init -q -b main "$checkout" || fail 'could not initialize the installed checkout'
  git -C "$checkout" -c user.name=Test -c user.email=test@example.invalid commit -q --allow-empty -m installed || fail 'could not commit installed state'
  installed=$(git -C "$checkout" rev-parse HEAD)
  git -C "$checkout" switch -qc reviewed || fail 'could not create the reviewed branch'
  git -C "$checkout" -c user.name=Test -c user.email=test@example.invalid commit -q --allow-empty -m reviewed || fail 'could not commit the review'
  reviewed=$(git -C "$checkout" rev-parse HEAD)
  git -C "$checkout" switch -q main || fail 'could not restore the installed state'

  "$tasks" add acceptance 'Check exact installed revision' --kind primary --queue >/dev/null || fail 'could not file the continuation'
  "$hold" hold operator-card --origin acceptance --title 'Install the revision' --reason 'Authorized local operator needed' \
    --action operator-install --category captain-only-fact --challenge 'Installation requires operation outside Firstmate' \
    --call-kind action --instruction 'Apply the reviewed commit in the installation.' --where chat >/dev/null || fail 'could not open the action'
  "$tasks" block acceptance --by operator-card --because 'Wait for exact installed revision' >/dev/null || fail 'could not block the continuation'
  identity=$("$hold" open operator-card --identity) || fail 'could not read the action identity'
  "$hold" install-bind operator-card delivered "$checkout" "$reviewed" >/dev/null || fail 'could not bind the review'
  "$hold" install-assign operator-card operator-7 'designation record' || fail 'could not record the operator'
  mkdir -p "$home/data/delivered"
  printf '%s\n' 'Operator install action: operator-card' > "$home/data/delivered/brief.md"

  # Interrupt the acknowledgement transport after the ordinary operation has rejected.
  # The failure must retain the receipt even with an unavailable inbox path.
  if [ -e "$home/state/inbox" ]; then
    mv "$home/state/inbox" "$home/interrupted-inbox" || fail 'could not isolate the interrupted inbox'
  fi
  : > "$home/state/inbox"
  rc=0
  "$ROOT/bin/fm-merge-local.sh" delivered > "$home/first-attempt.log" 2>&1 || rc=$?
  expect_code 1 "$rc" 'the ordinary local command did not reject the missing worker record'
  assert_grep 'no meta for task delivered' "$home/first-attempt.log" 'missing native rejection receipt'
  first=$(cat "$home/data/operator-card/operator-install.json")
  jq -e --arg identity "$identity" --arg reviewed "$reviewed" --arg installed "$installed" \
    '.identity == $identity and .revision == $reviewed and .operator == "operator-7" and .origin == "acceptance" and
    ((.rejection.receipt // "") | test("^fm-merge-local:[0-9a-f]{64}$")) and
    .rejection.exit_code == 1 and .rejection.observed_head == $installed and .rejection.checkout_clean == true' <<< "$first" >/dev/null ||
    fail 'ordinary merge did not persist the first rejection before publishing it'
  rm -f -- "$home/state/inbox"
  if [ -d "$home/interrupted-inbox" ]; then
    mv "$home/interrupted-inbox" "$home/state/inbox" || fail 'could not restore the inbox'
  fi
  rc=0
  "$ROOT/bin/fm-merge-local.sh" delivered > "$home/replayed-attempt.log" 2>&1 || rc=$?
  expect_code 1 "$rc" 'publication retry changed the ordinary rejection status'
  assert_equals "$first" "$(cat "$home/data/operator-card/operator-install.json")" 'publication retry changed the first receipt'

  primary=$("$inbox" drain) || fail 'primary could not read the durable notice'
  assert_contains "$primary" 'Installation rejection for acceptance' 'primary missed the first rejection'
  note=$(grep -l '^request_id=install-rejection-' "$home/state/inbox/"*.note) || fail 'rejection note is missing'
  note_id=${note##*/}; note_id=${note_id%.note}
  "$inbox" drain --ack "$note_id" >/dev/null || fail 'primary acknowledgement failed'
  rc=0
  "$ROOT/bin/fm-merge-local.sh" delivered > "$home/later-attempt.log" 2>&1 || rc=$?
  expect_code 1 "$rc" 'later retry changed the ordinary rejection status'
  assert_equals "$first" "$(cat "$home/data/operator-card/operator-install.json")" 'retry changed the first receipt'
  primary=$("$inbox" drain) || fail 'primary could not rearm the inbox'
  assert_not_contains "$primary" 'Installation rejection for acceptance' 'retry re-notified the primary'

  "$inbox" note 'Independent follow-up marker' >/dev/null || fail 'could not publish the next notice'
  primary=$("$inbox" drain) || fail 'primary could not read the next notice'
  assert_contains "$primary" 'Independent follow-up marker' 'primary did not reach the next notice'
  assert_not_contains "$primary" 'Installation rejection for acceptance' 'primary received the rejection twice'

  "$hold" install-receive operator-card operator-7 "$reviewed" 'operator acknowledged the reviewed commit' || fail 'operator receipt failed'
  printf '%s\n' 'The operator requests verification.' > "$home/completion-evidence"
  if "$hold" complete-action operator-card --evidence-file "$home/completion-evidence" 2>/dev/null; then
    fail 'the first rejection or acknowledgement released the pending installation'
  fi
  git -C "$checkout" merge --ff-only "$reviewed" >/dev/null || fail 'could not apply the reviewed revision in the fixture'
  "$hold" complete-action operator-card --evidence-file "$home/completion-evidence" >/dev/null || fail 'verified installation did not resume'
  continuation=$("$tasks" show acceptance) || fail 'could not read the resumed continuation'
  assert_contains "$continuation" 'blocked: no' 'exact installation did not release the continuation'
  note=$(grep -l '"task_id":"operator-card".*"mode":"action-completed"' "$home/state/inbox/"*.note) || fail 'missing continuation event'
  note_id=${note##*/}; note_id=${note_id%.note}
  "$inbox" drain --ack "$note_id" >/dev/null || fail 'continuation acknowledgement failed'
  "$hold" complete-action operator-card --evidence-file "$home/completion-evidence" >/dev/null || fail 'completion retry failed'
  primary=$("$inbox" drain) || fail 'could not reopen the primary inbox'
  assert_not_contains "$primary" 'action-completed' 'completion retry announced a second continuation'
  pass 'first rejection survives rearm, the primary acknowledges once, and exact installation resumes once'
)

test_brief_carries_the_intent_into_the_installation
test_brief_needs_a_mode_for_a_policy_installation
test_discarded_landing_has_nothing_to_bring
test_hand_edited_backlog_gets_the_add_command
test_unlinked_project_is_a_no_op
test_preserves_first_installation_rejection

echo "# fm-install-followup.test.sh: all assertions passed"
