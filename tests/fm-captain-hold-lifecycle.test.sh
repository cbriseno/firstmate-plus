#!/usr/bin/env bash
# End-to-end tests for captain-held tasks: the one primitive behind "a decision
# is simply a task waiting on the captain", its completion gate, its recorded
# answers, the record-divergence guard over its two records, and the legacy
# compatibility for pre-collapse decision identities.
# Use --intake-cas or FM_CAPTAIN_HOLD_TEST_INTAKE_CAS=1 for the atomic intake
# and its directly affected legacy lifecycle cases, without the full suite.
# FM_CAPTAIN_HOLD_TEST_INTAKE_CAS=core selects only the atomic intake cases.
# FM_CAPTAIN_HOLD_TEST_ANSWER_DELIVERY=1 selects saved-answer delivery/replay.
# FM_CAPTAIN_HOLD_TEST_MOOT=1 selects automatic moot-call retirement.
# Its core/recovery values split graph eligibility from recovery/compatibility.
# origin-proof selects the current-row-over-archive failure regression.
# archive-scope selects the archive read boundary when there is no current call.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$ROOT/bin/fm-timeout-lib.sh"

TEARDOWN="$ROOT/bin/fm-teardown.sh"
BEARINGS="$ROOT/bin/fm-bearings-snapshot.sh"
TMP_ROOT=$(fm_test_tmproot fm-captain-hold)
# Every Lavish lookup below reads this suite's own session store, never the
# operator's ~/.lavish-axi.
export LAVISH_AXI_STATE_DIR="$TMP_ROOT/lavish-state"
TASKS_AXI_BIN=$(command -v tasks-axi || true)

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }
TASKS_AXI_READER=$(python3 -c 'from pathlib import Path; import sys; print(Path(sys.argv[1]).resolve().parent.parent / "src")' "$TASKS_AXI_BIN")

make_home() {  # <name>
  local home="$TMP_ROOT/$1" fakebin
  mkdir -p "$home/data" "$home/state" "$home/config" "$home/projects"
  fm_test_tasks_toml "$home/.tasks.toml"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
  fakebin=$(fm_fakebin "$home")
  # Fault-injection wrappers retain the installed CLI's canonical reader.
  ln -s "$TASKS_AXI_READER" "$home/src"
  fm_fake_exit0 "$fakebin" tmux treehouse no-mistakes gh gh-axi
  printf '%s\n' "$home"
}

# The Lavish review adapter, run against this suite's isolated home. The
# machine-wide process-event claim root is redirected into the fixture so arming
# a review here can never contend with a real one on this machine.
run_lavish() {  # <home> <command args...>
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    "$ROOT/bin/fm-procevent-lavish.sh" "$@"
}

# The generic process-event runner, run against this suite's isolated home and
# its own claim root, so a review armed here can never contend with a real one.
run_procevent() {  # <home> <command args...>
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    "$ROOT/bin/fm-procevent.sh" "$@"
}

run_bearings() {  # <home> [extra args]
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_BEARINGS_NOW=2026-07-14T12:00:00Z \
    "$BEARINGS" --json "$@"
}

run_teardown() {  # <home> <id>
  local home=$1 id=$2
  PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$TEARDOWN" "$id"
}

tasks_in() {  # <home> <tasks-axi args...>
  local home=$1
  shift
  (cd "$home" && tasks-axi "$@")
}

run_captain() {  # <home> <command args...>
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-captain-hold.sh" "$@"
}

# Completes <id>'s captain-call inventory through a separate held task, because
# the origin task is never accepted as its own inventory entry.
complete_through_sibling() {  # <home> <origin-id>
  local home=$1 id=$2
  run_captain "$home" hold "$id-call" "${FM_TEST_CALL[@]}" --title "Sibling captain call for $id" \
    --reason "captain must decide the sibling call" --repo sample --origin "$id" >/dev/null \
    && run_captain "$home" complete "$id" "$id-call"
}

request_reconciles() {  # <home> <source-id> <task-id>...
  local home=$1 source_id=$2 id
  shift 2
  run_captain "$home" bind "$source_id" >/dev/null || return 1
  for id in "$@"; do printf '%s\n' "$id"; done \
    | run_captain "$home" reconcile-requests --source-id "$source_id" \
        --source "captured board result" >/dev/null
}

configure_merged_github() {  # <home>
  local home=$1
  cat > "$home/fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_LOG"
case "${1:-} ${2:-}" in
  "pr view")
    case " $* " in
      *statusCheckRollup*)
        printf '%s\n' '{"state":"OPEN","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","headRefOid":"1111111111111111111111111111111111111111","baseRefName":"main","statusCheckRollup":[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SUCCESS"}]}'
        ;;
      *headRefOid*) printf '%s\n' 1111111111111111111111111111111111111111 ;;
    esac
    ;;
  "pr merge") printf 'merged:\n  number: %s\n  status: ok\n' "${3:-}" ;;
  "api graphql")
    printf '%s\n' 'state=MERGED' 'merged=true' 'queued=false' 'base=main'
    ;;
  "api --paginate")
    case " $* " in
      *merge_queue*) ;;
      *) printf '%s\n' '[]' ;;
    esac
    ;;
  "api repos/"*) printf '%s\n' '{"name":"main","protected":false}' ;;
esac
SH
  cat > "$home/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_AXI_LOG"
case "${1:-} ${2:-}" in
  "pr view") printf 'pull_request:\n  number: %s\n  state: merged\n' "${3:-}" ;;
esac
SH
  chmod +x "$home/fakebin/gh" "$home/fakebin/gh-axi"
  : > "$home/gh.log"
  : > "$home/gh-axi.log"
}

run_pr_merge() {  # <home> <id> <url>
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" FM_TEST_GH_LOG="$home/gh.log" \
    FM_TEST_GH_AXI_LOG="$home/gh-axi.log" "$ROOT/bin/fm-pr-merge.sh" "$@"
}

wait_for_test_file() {  # <path> <pid>
  local path=$1 pid=$2 i=0
  while [ "$i" -lt 500 ]; do
    [ -e "$path" ] && return 0
    kill -0 "$pid" 2>/dev/null || return 1
    sleep 0.01
    i=$((i + 1))
  done
  return 1
}

install_reused_task_barriers() {  # <home>
  local home=$1
  cat > "$home/fakebin/perl" <<'SH'
#!/usr/bin/env bash
if [ "${FM_TEST_REUSE_TEARDOWN:-}" = 1 ] \
    && [ ! -e "${FM_TEST_REUSE_TEARDOWN_ONCE:-}" ]; then
  : > "$FM_TEST_REUSE_TEARDOWN_ONCE"
  : > "$FM_TEST_REUSE_TEARDOWN_READY"
  while [ ! -e "$FM_TEST_REUSE_TEARDOWN_RELEASE" ]; do
    "$FM_TEST_REAL_SLEEP" 0.01
  done
fi
exec "$FM_TEST_REAL_PERL" "$@"
SH
  cat > "$home/fakebin/sleep" <<'SH'
#!/usr/bin/env bash
if [ "${FM_TEST_REUSE_MERGE:-}" = 1 ] && [ "${1:-}" = 0.1 ] \
    && [ ! -e "${FM_TEST_REUSE_MERGE_ONCE:-}" ]; then
  : > "$FM_TEST_REUSE_MERGE_ONCE"
  : > "$FM_TEST_REUSE_MERGE_READY"
  while [ ! -e "$FM_TEST_REUSE_MERGE_RELEASE" ]; do
    "$FM_TEST_REAL_SLEEP" 0.01
  done
fi
exec "$FM_TEST_REAL_SLEEP" "$@"
SH
  chmod +x "$home/fakebin/perl" "$home/fakebin/sleep"
}

# The retired command surface, kept for one release as a shim; in-flight
# pre-collapse work still drives the lifecycle through these spellings.
run_shim() {  # <home> <command args...>
  local home=$1
  shift
  PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-decision-hold.sh" "$@"
}

write_origin_meta() {  # <home> <id> [kind] [data-dir] [worktree]
  local home=$1 id=$2 kind=${3:-scout}
  local data=${4:-$home/data} worktree=${5:-$home/projects/missing-$id}
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" \
    "worktree=$worktree" \
    "project=$home/projects/sample" \
    "harness=codex" \
    "kind=$kind" \
    "mode=$kind" \
    "spawn_gen=fixture-$id"
  # Lifecycle fixtures represent completed scouts with both required reports.
  if [ "$kind" = scout ]; then
    printf 'followups_reviewed=1\n' >> "$home/state/$id.meta"
    mkdir -p "$data/$id"
    printf '<!doctype html><title>Fixture report</title><p>Investigation complete.</p>\n' > "$data/$id/report.html"
  fi
}

# --- markdown-to-beads migration resolution ----------------------------------
#
# A home on the Beads backend no longer carries the legacy markdown ids a scout
# report attested: fm-hold-migration rehomed each held row under a prefixed fm-
# id and recorded its markdown identity in the row's notes as the exact line
# "migrated from data/backlog.md id <legacy id>". The fixture graph is driven
# through bd directly where possible because the npm-published tasks-axi ships
# the markdown backend only; the hold itself needs a beads-capable tasks-axi,
# so that family probes once and skips itself with an explicit reason on
# markdown-only installs, mirroring tests/fm-control-relaunch.test.sh.

# Build a fixture home whose configured backend is a scratch Beads graph.
# Echoes "<home>|<graph-beads-dir>". The graph repo dir is named "fm" because
# bd derives the row-id prefix from the repo directory name.
make_beads_home() {  # <name>
  local name=$1 case_dir home graph fb
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  graph="$case_dir/fm"
  mkdir -p "$home/data" "$home/config" "$home/projects" "$graph"
  (umask 077; mkdir -p "$home/state")
  git -C "$graph" init -q
  if ! (cd "$graph" && bd init >"$case_dir/bd-init.log" 2>&1); then
    cat "$case_dir/bd-init.log" >&2
    fail "fixture bd init failed on $graph"
  fi
  cat > "$home/.tasks.toml" <<EOF
backend = "beads"

[beads]
path = "$graph/.beads"
binary = "bd"
prefix = "fm"

[markdown]
path = "data/backlog.md"
archive = "data/done-archive.md"
done_keep = 10
EOF
  fb=$(fm_fakebin "$home")
  fm_fake_exit0 "$fb" tmux treehouse no-mistakes gh gh-axi
  printf '%s\n' "$home|$graph/.beads"
}

bdrow() {  # <beads-dir> <args...>
  BEADS_DIR="$1" bd "${@:2}"
}

# One capability probe for the migration family: can the installed tasks-axi
# operate on a beads-backed home? The npm-published tasks-axi cannot, and the
# hold fixture needs its beads backend; those installs skip with this reason.
probe_tasks_axi_beads() {
  local probe_home="$TMP_ROOT/.probe" probe_graph="$TMP_ROOT/.probe-fm"
  rm -rf "$probe_home" "$probe_graph"
  mkdir -p "$probe_home/data" "$probe_graph"
  git -C "$probe_graph" init -q
  (cd "$probe_graph" && bd init >/dev/null 2>&1) || return 1
  cat > "$probe_home/.tasks.toml" <<PROBEEOF
backend = "beads"

[beads]
path = "$probe_graph/.beads"
binary = "bd"
prefix = "fm"
PROBEEOF
  (cd "$probe_home" && tasks-axi list) >/dev/null 2>&1
}
TASKS_AXI_BEADS_OK=0
if bd --version >/dev/null 2>&1 && jq --version >/dev/null 2>&1 \
   && probe_tasks_axi_beads; then
  TASKS_AXI_BEADS_OK=1
fi

require_tasks_axi_beads() {  # <what>
  [ "$TASKS_AXI_BEADS_OK" = 1 ] && return 0
  # The single-case suites have no result without the backend. The mixed
  # suite still verifies the independent Markdown behavior.
  case "${FM_CAPTAIN_HOLD_TEST_PART:-0}" in
    53|54) printf 'skip: markdown-only tasks-axi: %s\n' "$1" ;;
    *) pass "skipped on markdown-only tasks-axi: $1" ;;
  esac
  return 1
}

write_scout_with_attested_inventory() {  # <home> <scout-id> <keys>
  local home=$1 scout=$2 keys=$3
  mkdir -p "$home/data/$scout"
  fm_write_meta "$home/state/$scout.meta" \
    "window=firstmate:fm-$scout" \
    "worktree=$home/projects/missing-$scout" \
    "project=$home/projects/sample" \
    "harness=codex" \
    "kind=scout" \
    "spawn_gen=fixture-$scout" \
    "decisions_reviewed=1" \
    "followups_reviewed=1" \
    "decision_keys=$keys"
  printf 'done: report complete\n' > "$home/state/$scout.status"
  printf '# Report\n\nThe investigation finished.\n' > "$home/data/$scout/report.md"
}

test_verify_resolves_a_hold_migrated_to_beads_notes() {
  local fixture home beads scout
  require_tasks_axi_beads "verify against a beads-migrated hold" || return 0
  fixture=$(make_beads_home migrated-notes)
  home=${fixture%%|*}
  beads=${fixture##*|}
  scout=sample-beads-scout
  (cd "$home" && BEADS_ACTOR=fixture tasks-axi add fm-herald-github-delete \
    "Delete the herald repo" --repo herald) >/dev/null 2>&1 \
    || fail "could not create the migrated hold fixture"
  (cd "$home" && BEADS_ACTOR=fixture tasks-axi hold fm-herald-github-delete \
    --kind captain --reason "captain must confirm the delete") >/dev/null 2>&1 \
    || fail "could not hold the migrated fixture row"
  bdrow "$beads" note fm-herald-github-delete \
    "Origin: herald-retire
Decision key: github-delete
State: awaiting captain decision.

migrated from data/backlog.md id herald-retire-decision-github-delete on 2026-09-04" \
    >/dev/null 2>&1 || fail "could not record the migration marker note"
  write_scout_with_attested_inventory "$home" "$scout" \
    herald-retire-decision-github-delete

  run_captain "$home" verify "$scout" >/dev/null \
    || fail "verify did not resolve the attested legacy id through its migrated beads row"
  pass "verify resolves a captain hold migrated to a beads row with a marker note"
}

# A tasks-axi stub that knows ONLY the row ids it is given. The real
# beads-capable tasks-axi resolves a bare legacy id onto its prefixed row
# itself, answering before any migration lookup runs; against this stub the
# migrated-hold resolution order is what has to answer.
write_known_rows_stub() {  # <fakebin> <row-id...>
  local fb=$1 known
  shift
  known=$(printf '%s|' "$@")
  cat > "$fb/tasks-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  --version) printf '%s\n' '0.2.6' ;;
  update)
    [ "${2:-}" = --help ] || exit 1
    printf '%s\n' '--archive-body'
    ;;
  mv)
    [ "${2:-}" = --help ] || exit 1
    printf '%s\n' 'usage: tasks-axi mv [<id>...]'
    ;;
  hold)
    [ "${2:-}" = --help ] || exit 1
    printf '%s\n' '  --kind captain'
    ;;
  show)
    case "${2:-}" in
      @KNOWN@) ;;
      *) printf 'error: no task %s in this backlog\ncode: NOT_FOUND\n' "${2:-}" >&2; exit 1 ;;
    esac
    printf '%s\n' 'task:'
    printf '  id: %s\n' "$2"
    printf '%s\n' '  state: queued' '  held: yes' '  blocked: no' \
      '  hold_kind: captain' '  body: ""'
    ;;
  *) exit 1 ;;
esac
SH
  sed -i.bak "s%@KNOWN@%${known%|}%" "$fb/tasks-axi"
  rm -f "$fb/tasks-axi.bak"
  chmod +x "$fb/tasks-axi"
}

test_verify_resolves_a_hold_migrated_under_the_configured_prefix() {
  local fixture home scout out
  require_tasks_axi_beads "verify against a prefix-migrated hold" || return 0
  fixture=$(make_beads_home migrated-prefix)
  home=${fixture%%|*}
  scout=sample-prefix-scout
  (cd "$home" && BEADS_ACTOR=fixture tasks-axi add fm-other-legacy-row \
    "Second migrated hold" --repo sample) >/dev/null 2>&1 \
    || fail "could not create the prefix-migrated fixture row"
  (cd "$home" && BEADS_ACTOR=fixture tasks-axi hold fm-other-legacy-row \
    --kind captain --reason "captain must decide") >/dev/null 2>&1 \
    || fail "could not hold the prefix-migrated fixture row"
  # No row in this graph carries a marker note, so the narrowed prefix guess is
  # the only resolution left for the attested legacy id.
  write_known_rows_stub "$(fm_fakebin "$home")" fm-other-legacy-row
  write_scout_with_attested_inventory "$home" "$scout" other-legacy-row

  run_captain "$home" verify "$scout" >/dev/null \
    || fail "verify did not resolve the legacy id under the configured prefix"
  out=$(run_captain "$home" complete "$scout" other-legacy-row) \
    || fail "the completion gate refused the prefix-resolved hold"
  assert_contains "$out" "other-legacy-row=fm-other-legacy-row" \
    "completion did not name the row the prefix guess attested against"
  pass "verify resolves a captain hold whose id is the legacy id under the configured prefix"
}

# The prefix guess is a name, not evidence: when a row actually carries the
# migration marker, that row is the one attested even though an unrelated
# captain-held task occupies the <prefix>-<legacy id> name.
test_marker_noted_row_wins_over_a_prefix_namesake() {
  local fixture home beads scout row out
  require_tasks_axi_beads "prefer a marker-noted row over a prefix namesake" || return 0
  fixture=$(make_beads_home migrated-marker-wins)
  home=${fixture%%|*}
  beads=${fixture##*|}
  scout=sample-marker-wins-scout
  for row in fm-dual-row fm-marked-dual-row fm-solo-row; do
    (cd "$home" && BEADS_ACTOR=fixture tasks-axi add "$row" "Captain call $row" \
      --repo sample) >/dev/null 2>&1 || fail "could not create the fixture row $row"
    (cd "$home" && BEADS_ACTOR=fixture tasks-axi hold "$row" --kind captain \
      --reason "captain must decide") >/dev/null 2>&1 \
      || fail "could not hold the fixture row $row"
  done
  bdrow "$beads" note fm-marked-dual-row \
    "migrated from data/backlog.md id dual-row on 2026-09-04" \
    >/dev/null 2>&1 || fail "could not record the migration marker note"
  write_known_rows_stub "$(fm_fakebin "$home")" \
    fm-dual-row fm-marked-dual-row fm-solo-row
  write_scout_with_attested_inventory "$home" "$scout" "dual-row,solo-row"

  out=$(run_captain "$home" complete "$scout" dual-row solo-row) \
    || fail "the completion gate refused an inventory carrying both migrated shapes"
  assert_not_contains "$out" "dual-row=fm-dual-row" \
    "the bare prefix namesake shadowed the row carrying the migration marker"
  assert_contains "$out" "solo-row=fm-solo-row" \
    "completion did not name the row the prefix guess attested against"
  run_captain "$home" verify "$scout" >/dev/null \
    || fail "verify did not re-resolve both migrated shapes after completion"
  pass "the marker-noted row wins over an unrelated row holding the prefix namesake"
}

test_complete_accepts_a_migrated_inventory_on_beads() {
  local fixture home scout
  require_tasks_axi_beads "complete against a beads-migrated hold" || return 0
  fixture=$(make_beads_home migrated-complete)
  home=${fixture%%|*}
  beads=${fixture##*|}
  scout=sample-complete-scout
  (cd "$home" && BEADS_ACTOR=fixture tasks-axi add fm-herald-github-delete \
    "Delete the herald repo" --repo herald) >/dev/null 2>&1 \
    || fail "could not create the migrated hold fixture"
  (cd "$home" && BEADS_ACTOR=fixture tasks-axi hold fm-herald-github-delete \
    --kind captain --reason "captain must confirm the delete") >/dev/null 2>&1 \
    || fail "could not hold the migrated fixture row"
  bdrow "$beads" note fm-herald-github-delete \
    "migrated from data/backlog.md id herald-retire-decision-github-delete on 2026-09-04" \
    >/dev/null 2>&1 || fail "could not record the migration marker note"
  fm_write_meta "$home/state/$scout.meta" \
    "window=firstmate:fm-$scout" \
    "worktree=$home/projects/missing-$scout" \
    "project=$home/projects/sample" \
    "harness=codex" \
    "kind=scout" \
    "spawn_gen=fixture-$scout"
  printf 'done: report complete\n' > "$home/state/$scout.status"
  mkdir -p "$home/data/$scout"
  printf '# Report\n\nThe investigation finished.\n' > "$home/data/$scout/report.md"

  run_captain "$home" complete "$scout" herald-retire-decision-github-delete >/dev/null \
    || fail "the completion gate refused an inventory resolved through a migrated beads row"
  assert_grep "decision_keys=herald-retire-decision-github-delete" \
    "$home/state/$scout.meta" \
    "the attestation did not record the attested legacy id"
  run_captain "$home" verify "$scout" >/dev/null \
    || fail "verify did not re-resolve the attested legacy id after completion"
  pass "the completion gate attests an inventory resolved through a migrated beads row"
}

test_verify_names_the_unresolvable_legacy_id_once() {
  local fixture home scout err rc
  require_tasks_axi_beads "verify an unresolvable beads legacy id" || return 0
  fixture=$(make_beads_home migrated-absent)
  home=${fixture%%|*}
  scout=sample-absent-scout
  write_scout_with_attested_inventory "$home" "$scout" ghost-legacy-id

  rc=0
  err=$(run_captain "$home" verify "$scout" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "verify accepted an attested id that resolves to nothing"
  assert_contains "$err" "ghost-legacy-id" \
    "the refusal did not name the id it could not resolve"
  [ "$(printf '%s\n' "$err" | grep -c '^fm-captain-hold:')" = 1 ] \
    || fail "the refusal emitted more than one line: $err"
  pass "an unresolvable legacy id is refused once, naming the id"
}

test_verify_resolves_a_pre_collapse_key_through_its_derived_marker() {
  local fixture home beads scout
  require_tasks_axi_beads "verify a derived pre-collapse key" || return 0
  fixture=$(make_beads_home migrated-derived)
  home=${fixture%%|*}
  beads=${fixture##*|}
  scout=sample-derived-scout
  # The row was migrated under the DERIVED pre-collapse identity, keyed by a
  # bare decision key the origin's old metadata attests.
  (cd "$home" && BEADS_ACTOR=fixture tasks-axi add fm-dec-call \
    "Migrated pre-collapse call" --repo sample) >/dev/null 2>&1 \
    || fail "could not create the derived-marker fixture row"
  (cd "$home" && BEADS_ACTOR=fixture tasks-axi hold fm-dec-call \
    --kind captain --reason "captain must decide") >/dev/null 2>&1 \
    || fail "could not hold the derived-marker fixture row"
  bdrow "$beads" note fm-dec-call \
    "migrated from data/backlog.md id $scout-decision-github-delete on 2026-09-04" \
    >/dev/null 2>&1 || fail "could not record the derived-id marker note"
  write_scout_with_attested_inventory "$home" "$scout" github-delete

  run_captain "$home" verify "$scout" >/dev/null \
    || fail "verify did not probe the derived pre-collapse identity for its migrated row"
  pass "a pre-collapse key resolves through its derived identity's migration marker"
}

# The captain-hold mutation wrapper must address the configured backend like
# the transition library does: on a beads-configured home its hold/answer/done
# calls reach tasks-axi with no markdown file override. Fully portable - the
# stubbed tasks-axi fakes the beads backend, so no bd or beads-capable install
# is needed.
test_captain_hold_mutations_address_the_beads_backend() {
  local home id fb log
  home="$TMP_ROOT/captain-stub-beads/home"
  mkdir -p "$home/data" "$home/config" "$home/projects" "$home/state"
  cat > "$home/.tasks.toml" <<'EOF'
backend = "beads"

[beads]
path = "graph/.beads"
binary = "bd"
prefix = "fm"
EOF
  id=fm-stub-held-row
  fb=$(fm_fakebin "$home")
  log="$home/tasks-axi-calls"
  cat > "$fb/tasks-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "@LOG@"
case "${1:-}" in
  --version) printf '%s\n' '0.2.6' ;;
  update)
    if [ "${2:-}" = --help ]; then
      printf '%s\n' '--archive-body'
      exit 0
    fi
    case " $* " in
      *" --file "*)
        printf '%s\n' 'error: beads update received a markdown file override' >&2
        exit 1
        ;;
    esac
    stub_prev=
    stub_path=
    for stub_arg in "$@"; do
      if [ "$stub_prev" = --body-file ]; then stub_path=$stub_arg; fi
      stub_prev=$stub_arg
    done
    [ -n "$stub_path" ] && cp -- "$stub_path" "@HOME@/last-body"
    printf 'ok: update %s\n' "${2:-}"
    ;;
  mv)
    [ "${2:-}" = --help ] || exit 1
    printf '%s\n' 'usage: tasks-axi mv [<id>...]'
    ;;
  hold)
    case " $* " in
      *" --help "*) printf '%s\n' '  --kind captain' ; exit 0 ;;
      *" --file "*)
        printf '%s\n' 'error: beads hold received a markdown file override' >&2
        exit 1
        ;;
    esac
    printf 'ok: hold %s\n' "${2:-}"
    ;;
  done)
    [ "${2:-}" = "@ID@" ] || exit 1
    case " $* " in
      *" --file "*)
        printf '%s\n' 'error: beads done received a markdown file override' >&2
        exit 1
        ;;
    esac
    printf 'ok: done %s\n' "${2:-}"
    ;;
  show)
    [ "${2:-}" = "@ID@" ] || exit 1
    case " $* " in
      *" --file "*)
        printf '%s\n' 'error: beads show received a markdown file override' >&2
        exit 1
        ;;
    esac
    printf '%s\n' 'task:'
    printf '  id: %s\n' "@ID@"
    printf '%s\n' '  state: queued' '  held: yes' '  blocked: no' \
      '  hold_kind: captain'
    if [ -f "@HOME@/last-body" ]; then
      printf '%s' '  body: '
      perl -MJSON::PP -e 'local $/; print encode_json(<STDIN>)' < "@HOME@/last-body"
      printf '\n'
    else
      printf '%s\n' '  body: ""'
    fi
    ;;
  *) exit 1 ;;
esac
SH
  sed -i.bak "s|@HOME@|$home|g; s|@ID@|$id|g; s|@LOG@|$log|g" "$fb/tasks-axi"
  rm -f "$fb/tasks-axi.bak"
  chmod +x "$fb/tasks-axi"

  PATH="$fb:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-captain-hold.sh" hold "$id" "${FM_TEST_CALL[@]}" --reason "captain must decide" >/dev/null \
    || fail "holding on a beads-configured home failed without a markdown backlog"
  assert_grep "hold $id" "$log" \
    "the captain-hold mutation never reached the configured backend"

  decision="$home/captain-decision.txt"
  printf 'Ship the gold-only plan.\n' > "$decision"
  PATH="$fb:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-captain-hold.sh" answer "$id" --decision-file "$decision" >/dev/null \
    || fail "answering on a beads-configured home failed without a markdown backlog"
  assert_grep "update $id --body-file" "$log" \
    "the captain answer never reached the configured backend"
  assert_grep "done $id" "$log" \
    "the captain answer close never reached the configured backend"
  assert_no_grep " --file " "$log" \
    "a captain-hold mutation passed a markdown file override to a beads home"
  pass "captain-hold mutations address the beads backend without a markdown override"
}

# A Beads workspace with due.required and no types.custom captain type is the
# live fleet shape. hold must still create a fresh captain row there: waive
# due rather than invent one, and map to native type task rather than register
# a Beads captain issue type.
test_hold_creates_a_captain_row_when_beads_requires_due_without_custom_type() {
  local fixture home beads id show issue_type
  require_tasks_axi_beads "captain-hold create under due.required without types.custom" || return 0
  fixture=$(make_beads_home due-required-no-custom-type)
  home=${fixture%%|*}
  beads=${fixture##*|}
  printf '\ndue:\n    required: true\n' >> "$beads/config.yaml"
  if bdrow "$beads" create "raw task" --id fm-raw-task --type task --json >/dev/null 2>&1; then
    fail "bd created a task without --due; the due.required fixture is not in force"
  fi
  if bdrow "$beads" create "raw captain" --id fm-raw-captain --type captain --due 2099-01-01 --json >/dev/null 2>&1; then
    fail "bd accepted --type captain; the fixture still has a types.custom captain registration"
  fi
  id=fm-fresh-captain-call
  run_captain "$home" hold "$id" "${FM_TEST_CALL[@]}" --title "Choose the sample route" \
    --reason "captain must decide" --repo sample >/dev/null \
    || fail "hold could not create a captain row under due.required without types.custom"
  show=$(tasks_in "$home" show "$id") || fail "the created captain row is missing"
  assert_contains "$show" "hold_kind: captain" \
    "the created row is not captain-held"
  assert_contains "$show" "kind: captain" \
    "the created row lost its captain backlog kind"
  issue_type=$(bdrow "$beads" show "$id" --json \
    | jq -r 'if type == "array" then .[0].issue_type else .issue_type end')
  [ "$issue_type" = task ] \
    || fail "create did not map to native Beads type task, got ${issue_type:-empty}"
  pass "hold creates a captain row when Beads requires due and has no captain type"
}

# Reproduces the loss exactly with privacy-safe synthetic names: the investigation
# and visual review have ended, the only genuine unresolved captain call is report
# prose, no held backlog item or open status exists, and the authoritative
# Bearings view correctly omits it. Completion must now refuse before teardown can
# erase the source.
test_uninventoried_report_decision_refuses_completion() {
  local home id json rc
  home=$(make_home omitted-decision)
  id=sample-route-review
  mkdir -p "$home/data/$id"
  cat > "$home/data/backlog.md" <<EOF
## In flight
- [ ] $id - Investigate sample routing (repo: sample) (kind: scout) (since 2026-07-14)

## Queued

## Done
EOF
  write_origin_meta "$home" "$id"
  printf 'done: report and visual review complete\n' > "$home/state/$id.status"
  cat > "$home/data/$id/report.md" <<'EOF'
# Sample route review

The evidence is complete.
The captain still needs to choose route north or route south before follow-up work starts.
EOF

  json=$(run_bearings "$home") || fail "Bearings failed for unresolved-call regression"
  printf '%s' "$json" | jq -e '
    (.decisions_open | length) == 0
      and (.gates | length) == 0
      and (.reports | any(.id == "sample-route-review"))
  ' >/dev/null || fail "the pre-policy omission shape was not reproduced: $json"

  set +e
  run_teardown "$home" "$id" > "$home/teardown.out" 2> "$home/teardown.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "completed investigation teardown erased a report-only unresolved captain call"
  assert_present "$home/state/$id.meta" "refused completion must preserve investigation metadata"
  assert_grep "REFUSED" "$home/teardown.err" "refusal must be explicit"
  pass "report-only unresolved captain call is reproduced and completion refuses before loss"
}

# The completion gate on the collapsed primitive: an origin with open keyed
# status decisions refuses --none, refuses an inventory naming absent tasks,
# attests a verified inventory of captain-held task ids, and transfers every
# still-open status decision to that durable inventory.
test_completion_gate_attests_and_transfers() {
  local home id json open before after
  home=$(make_home completion-gate)
  id=sample-systems-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Investigate sample systems" --kind scout --repo sample --start >/dev/null \
    || fail "could not create investigation backlog fixture"
  write_origin_meta "$home" "$id"
  cat > "$home/state/$id.status" <<'EOF'
working: report drafted
needs-decision [key=route]: choose route north or route south
needs-decision [key=access]: choose open or restricted sample access
EOF
  cat > "$home/data/$id/report.md" <<'EOF'
# Sample systems review

Two choices remain unresolved: the route and the sample access level.
A separate recommendation is already resolved and requires no captain action.
EOF

  if run_captain "$home" complete "$id" --none > "$home/none.out" 2> "$home/none.err"; then
    fail "--none attested while captain calls were still open in the status stream"
  fi
  assert_no_grep "decisions_reviewed=1" "$home/state/$id.meta" \
    "failed completion recorded a false completion attestation"
  if run_captain "$home" complete "$id" sample-route-call > "$home/absent.out" 2> "$home/absent.err"; then
    fail "completion accepted an inventory entry that names no task"
  fi

  run_captain "$home" hold sample-route-call "${FM_TEST_CALL[@]}" \
    --title "Choose route: north, south" --reason "captain route and access choices pending" \
    --repo sample --origin "$id" >/dev/null \
    || fail "could not register the captain-held task"
  run_captain "$home" hold sample-route-call "${FM_TEST_CALL[@]}" \
    --title "Choose route: north, south" --reason "captain route and access choices pending" \
    --repo sample >/dev/null \
    || fail "idempotent hold retry failed"
  [ "$(grep -cE "^- \[ \] sample-route-call -" "$home/data/backlog.md")" = 1 ] \
    || fail "idempotent retry duplicated the captain-held task"
  if run_captain "$home" hold sample-route-call "${FM_TEST_CALL[@]}" --title "A different title" \
    --reason "captain route and access choices pending" > "$home/title.out" 2> "$home/title.err"; then
    fail "hold accepted a changed title on an existing task"
  fi

  FM_STATE_OVERRIDE="$home/state" bash -c '
    . "$1"
    fm_wake_status_mark_current "$2" "$3"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$home/state" "$home/state/$id.status" \
    || fail "could not prime the announced decision baseline"
  run_captain "$home" complete "$id" sample-route-call >/dev/null \
    || fail "shared investigation completion gate failed"
  FM_STATE_OVERRIDE="$home/state" bash -c '
    . "$1"; fm_wake_signal_seen_current "$2" "$3"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$home/state" "$home/state/$id.status" \
    || fail "captain-held bookkeeping closes re-woke their own home"
  assert_grep "decisions_reviewed=1" "$home/state/$id.meta" "completion attestation missing"
  assert_grep "decision_keys=sample-route-call" "$home/state/$id.meta" "inventory was not recorded as task ids"
  open=$(bash -c '. "$1"; status_open_decisions "$2"' _ \
    "$ROOT/bin/fm-classify-lib.sh" "$home/state/$id.status")
  [ -z "$open" ] || fail "captain-held transfer did not close the live status decisions: $open"
  sed -E 's/ \[at=[0-9]+\]//' "$home/state/$id.status" | grep -F 'captain-held [key=route]: tracked by sample-route-call' >/dev/null \
    || fail "the transfer line does not name the tracking inventory"

  before=$(shasum -a 256 "$home/data/backlog.md" | awk '{print $1}')
  json=$(run_bearings "$home") || fail "Bearings failed with a captain-held task"
  after=$(shasum -a 256 "$home/data/backlog.md" | awk '{print $1}')
  [ "$before" = "$after" ] || fail "Bearings mutated the authoritative backlog"
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.id == "sample-route-call" and .verb == "captain-hold" and .owner == "(main)"))
      and (.gates | any(.id == "sample-route-call") | not)
  ' >/dev/null || fail "Bearings did not surface the captain-held task: $json"

  run_teardown "$home" "$id" >/dev/null 2> "$home/teardown.err" \
    || fail "reviewed investigation teardown failed: $(cat "$home/teardown.err")"
  tasks_in "$home" "done" "$id" --report "data/$id/report.md" --keep 0 >/dev/null \
    || fail "could not archive completed investigation"
  json=$(run_bearings "$home") || fail "Bearings failed after source teardown and archival"
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.id == "sample-route-call" and .verb == "captain-hold"))
      and (.in_flight | any(.id == "sample-systems-review") | not)
  ' >/dev/null || fail "teardown or archival erased a captain-held task: $json"
  pass "the completion gate attests captain-held inventory and transfers open status decisions"
}

# The recorded-answer rule: answering closes with the captain's exact words, an
# exact retry is idempotent, a drifted retry is rejected, dependent work routed
# behind the answered task is released by the close, and the completion gate is
# satisfied only by a recorded answer.
test_answer_records_and_closes() {
  local home id json show
  home=$(make_home answer-close)
  id=sample-guard-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Guard the answer path" --kind scout --repo sample --start >/dev/null \
    || fail "could not create the answer-guard origin"
  write_origin_meta "$home" "$id"
  printf 'done: report complete\n' > "$home/state/$id.status"
  printf '# Guard review\n\nOne captain choice remains.\n' > "$home/data/$id/report.md"
  run_captain "$home" hold sample-guard-call "${FM_TEST_CALL[@]}" \
    --title "Choose the guard option" --reason "captain guard choice pending" --repo sample >/dev/null \
    || fail "could not register the captain-held task"
  run_captain "$home" complete "$id" sample-guard-call >/dev/null \
    || fail "completion failed for the held inventory"
  tasks_in "$home" add sample-guard-work "Apply the guard option" \
    --kind ship --repo sample --blocked-by sample-guard-call >/dev/null \
    || fail "could not route work behind the captain-held task"

  printf '' > "$home/empty.txt"
  if run_captain "$home" answer sample-guard-call --decision-file "$home/empty.txt" \
    > "$home/empty-answer.out" 2> "$home/empty-answer.err"; then
    fail "answer accepted an empty captain decision"
  fi
  if run_captain "$home" answer sample-guard-call > "$home/bare-answer.out" 2> "$home/bare-answer.err"; then
    fail "answer accepted a close with no captain decision file at all"
  fi
  printf 'An answer the captain never gave.\n' > "$home/invented.txt"
  if run_captain "$home" answer sample-absent-call --decision-file "$home/invented.txt" \
    > "$home/absent-answer.out" 2> "$home/absent-answer.err"; then
    fail "answer invented a resolution for a task that does not exist"
  fi
  if run_captain "$home" answer sample-guard-work --decision-file "$home/invented.txt" \
    > "$home/unheld-answer.out" 2> "$home/unheld-answer.err"; then
    fail "answer closed a task that is not held for the captain"
  fi
  show=$(tasks_in "$home" show sample-guard-call --full)
  assert_contains "$show" "state: queued" "a refused answer closed the captain-held task"
  assert_contains "$show" "held: yes" "a refused answer released the captain-held task"

  printf 'Captain chose the guard option.\n' > "$home/guard-decision.txt"
  run_captain "$home" answer sample-guard-call --decision-file "$home/guard-decision.txt" >/dev/null \
    || fail "answer could not close the captain-held task"
  show=$(tasks_in "$home" show sample-guard-call --full)
  assert_contains "$show" "state: done" "an answered captain-held task did not close"
  assert_contains "$show" "Resolution recorded by fm-captain-hold" "the answered task lost the decision record"
  assert_contains "$show" "Resolution mode: answered" "the answered task did not record its close path"
  assert_contains "$show" "Captain chose the guard option." \
    "the answered task did not record the captain decision text"
  run_captain "$home" answer sample-guard-call --decision-file "$home/guard-decision.txt" >/dev/null \
    || fail "identical answer retry was not idempotent"
  printf 'Captain chose something else entirely.\n' > "$home/drifted.txt"
  if run_captain "$home" answer sample-guard-call --decision-file "$home/drifted.txt" \
    > "$home/drifted-answer.out" 2> "$home/drifted-answer.err"; then
    fail "answer retry accepted a different captain decision"
  fi
  # The answered call releases the work routed behind it: a Done blocker reads
  # as resolved everywhere.
  show=$(tasks_in "$home" show sample-guard-work --full)
  assert_contains "$show" "blocked: no" "the recorded answer did not release dependent work"
  run_captain "$home" verify "$id" >/dev/null \
    || fail "an answered captain call did not satisfy the completion gate"
  json=$(run_bearings "$home") || fail "Bearings failed after the answer"
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.id == "sample-guard-call") | not)
      and (.gates | any(.id == "sample-guard-call") | not)
      and (.landed | any(.id == "sample-guard-call") | not)
  ' >/dev/null || fail "an answered captain call still renders somewhere it should not: $json"
  pass "answer records the captain's words, closes idempotently, and releases routed work"
}

# --release lifts the hold instead of closing, preserving the work item's own
# body under the record; a re-held task later accepts a new answer.
test_release_frees_held_work() {
  local home show out snap
  home=$(make_home release-work)
  cat > "$home/widget-body.txt" <<'EOF'
The widget plan body. Literal escape: \n. Unicode: café.
Captain hold set: 2025-01-02T03:04:05Z
EOF
  tasks_in "$home" add sample-widget "Ship the sample widget" --kind ship --repo sample \
    --body-file "$home/widget-body.txt" >/dev/null \
    || fail "could not create the held work item"
  FM_CAPTAIN_HOLD_NOW=2026-06-01T12:00:00Z run_captain "$home" hold sample-widget "${FM_TEST_CALL[@]}" \
    --reason "captain go needed before shipping" >/dev/null \
    || fail "could not hold the work item for the captain"
  printf 'Not urgent; ship it as planned.\n' > "$home/go.txt"
  run_captain "$home" answer sample-widget --decision-file "$home/go.txt" --release >/dev/null \
    || fail "answer --release failed on the held work item"
  show=$(tasks_in "$home" show sample-widget --full)
  assert_contains "$show" "state: queued" "a released work item did not stay queued"
  assert_contains "$show" "held: no" "a released work item kept its hold"
  assert_contains "$show" "Resolution mode: released" "the release did not record its close path"
  assert_contains "$show" "Not urgent; ship it as planned." "the release lost the captain's words"
  assert_contains "$show" "The widget plan body." "the release destroyed the work item body"
  assert_contains "$show" 'Literal escape: \\n. Unicode: café.' \
    "the release corrupted escaped or Unicode body text"
  assert_contains "$show" "Captain hold set: 2025-01-02T03:04:05Z" \
    "hold stamping deleted matching user content outside the leading stamp"
  run_captain "$home" answer sample-widget --decision-file "$home/go.txt" --release >/dev/null \
    || fail "identical release retry was not idempotent"
  if run_captain "$home" answer sample-widget --decision-file "$home/go.txt" \
    > "$home/wrong-mode.out" 2> "$home/wrong-mode.err"; then
    fail "a released answer replay without --release reported completion"
  fi
  assert_grep "mode released" "$home/wrong-mode.err" \
    "the mismatched replay did not name the recorded release mode"
  show=$(tasks_in "$home" show sample-widget --full)
  assert_contains "$show" "state: queued" "a mismatched release replay closed the work item"
  assert_contains "$show" "held: no" "a mismatched release replay re-held the work item"

  tasks_in "$home" add sample-empty-label-widget "Ship without a display label" \
    --kind ship --repo sample >/dev/null
  run_captain "$home" hold sample-empty-label-widget "${FM_TEST_CALL[@]}" --reason "captain go needed" >/dev/null
  out=$(printf 'sample-empty-label-widget\tgo\t\trelease\n' \
    | run_captain "$home" answers --source "empty-label release fixture") \
    || fail "an empty answer label shifted the release close mode"
  assert_contains "$out" "closed: sample-empty-label-widget" \
    "the empty-label release was not accepted"
  show=$(tasks_in "$home" show sample-empty-label-widget --full)
  assert_contains "$show" "state: queued" "an empty-label release completed its work item"
  assert_contains "$show" "held: no" "an empty-label release did not lift the hold"
  assert_contains "$show" "Resolution mode: released" \
    "an empty-label release recorded the wrong close mode"

  # A NEW captain gate on the same task later takes a NEW answer.
  FM_CAPTAIN_HOLD_NOW=2026-07-14T12:00:00Z run_captain "$home" hold sample-widget "${FM_TEST_CALL[@]}" \
    --reason "captain pricing call needed" >/dev/null \
    || fail "could not re-hold the released work item"
  snap=$(PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_SNAPSHOT_NOW=2026-07-14T12:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json) || fail "fleet snapshot failed after re-hold"
  printf '%s' "$snap" | jq -e '
    .backlog.records[] | select(.id == "sample-widget")
    | .hold_set == "2026-07-14T12:00:00Z"
      and .hold_age_days == 0
      and .hold_bucket == "live"
  ' >/dev/null || fail "a new hold lifecycle reused historical timestamp or answer text: $snap"
  printf 'Price it at nine dollars.\n' > "$home/price.txt"
  run_captain "$home" answer sample-widget --decision-file "$home/price.txt" --release >/dev/null \
    || fail "a re-held task refused a new answer"
  show=$(tasks_in "$home" show sample-widget --full)
  assert_contains "$show" "Price it at nine dollars." "the new answer was not recorded"
  assert_contains "$show" "Not urgent; ship it as planned." "the new answer erased the earlier record"

  tasks_in "$home" "done" sample-widget >/dev/null \
    || fail "could not complete the released work item normally"
  if run_captain "$home" answer sample-widget --decision-file "$home/price.txt" \
    > "$home/closed-wrong-mode.out" 2> "$home/closed-wrong-mode.err"; then
    fail "a completed release replay without --release reported an answer"
  fi
  assert_grep "mode released" "$home/closed-wrong-mode.err" \
    "the completed replay did not name the recorded release mode"
  show=$(tasks_in "$home" show sample-widget --full)
  assert_contains "$show" "state: done" "a refused completed replay changed task state"
  pass "release frees held work with the captain's words recorded and the body preserved"
}

resolution_records_in() {  # <home> <task-id>
  tasks_in "$1" show "$2" --full | grep -o 'Resolution recorded by fm-captain-hold\.' | wc -l | tr -d ' '
}

# A channel that declares no close mode - the Deck for a card with no composed
# close, chat through fm-send --resolve-key - must never complete work that is
# still in flight: the backlog lifecycle state, not kind, title, or worker
# metadata, decides release versus close, and explicit modes keep their meaning.
test_undeclared_close_releases_in_flight_work() {
  local home identity current out show
  home=$(make_home undeclared-close)

  # An in-flight ship with a live recorded worker, answered exactly as the Deck
  # sends it: a guarded single keyed row with no close mode.
  tasks_in "$home" add live-ship "Cut the notification flood" --kind ship --repo sample --start >/dev/null \
    || fail "could not dispatch the in-flight ship fixture"
  write_origin_meta "$home" live-ship ship
  FM_CAPTAIN_HOLD_NOW=2026-06-01T12:00:00Z run_captain "$home" hold live-ship "${FM_TEST_CALL[@]}" \
    --reason "what to do with the uncommitted leftovers" >/dev/null || fail "could not hold the in-flight ship"
  identity=$(run_captain "$home" open live-ship --identity) || fail "cannot read the in-flight call identity"
  out=$(printf 'live-ship\tright\tCut the notification flood\n' \
    | run_captain "$home" answers --source "captain's deck" --expected-identity "$identity") \
    || fail "the guarded undeclared answer failed: $out"
  assert_contains "$out" "closed: live-ship" "the guarded undeclared answer was not accepted"
  show=$(tasks_in "$home" show live-ship --full)
  assert_contains "$show" "state: in_flight" "an undeclared answer completed in-flight work"
  assert_contains "$show" "held: no" "an undeclared answer left in-flight work held"
  assert_contains "$show" "Resolution mode: released" "an undeclared answer on in-flight work did not record a release"
  assert_contains "$show" "Answer: right" "the release lost the captain's answer"
  assert_present "$home/state/live-ship.meta" "answering touched the worker record"
  run_captain "$home" resolved live-ship 1 || fail "a settled release did not read as resolved for the Deck"
  if run_captain "$home" open live-ship; then fail "a released call still reads as an open captain call"; fi

  # Retries: the guarded retry of the same occurrence is stale and changes
  # nothing; the unguarded exact replay (fm-send, captured boards) is a no-op.
  printf 'live-ship\tright\tCut the notification flood\n' \
    | expect_intake_refusal "$home" 3 identity-conflict not-open answers --source "captain's deck" \
      --expected-identity "$identity"
  out=$(printf 'live-ship\tright\tCut the notification flood\n' \
    | run_captain "$home" answers --source "captain's deck") || fail "the exact undeclared replay was refused: $out"
  assert_contains "$out" "closed: live-ship" "the exact undeclared replay was not idempotent"
  assert_equals 1 "$(resolution_records_in "$home" live-ship)" "the undeclared replay recorded a second answer"
  assert_contains "$(tasks_in "$home" show live-ship --full)" "state: in_flight" "the undeclared replay completed the work"

  # A stale occurrence of a later call on the same task is refused; the current
  # one releases again and still never completes the work.
  FM_CAPTAIN_HOLD_NOW=2026-06-01T12:00:00Z run_captain "$home" hold live-ship "${FM_TEST_CALL[@]}" \
    --reason "a second question while the work runs" >/dev/null || fail "could not re-hold the in-flight ship"
  current=$(run_captain "$home" open live-ship --identity) || fail "cannot read the re-held identity"
  printf 'live-ship\tleft\tCut the notification flood\n' \
    | expect_intake_refusal "$home" 3 identity-conflict mismatch answers --source "captain's deck" \
      --expected-identity "$identity"
  printf 'live-ship\tleft\tCut the notification flood\n' \
    | run_captain "$home" answers --source "captain's deck" --expected-identity "$current" >/dev/null \
    || fail "the current occurrence was refused"
  show=$(tasks_in "$home" show live-ship --full)
  assert_contains "$show" "state: in_flight" "the second undeclared answer completed in-flight work"
  assert_contains "$show" "Resolution mode: released" "the second undeclared answer did not release"

  # Dispatched work whose worker record is gone is still in flight by its
  # lifecycle state; missing metadata never turns the answer into a close.
  tasks_in "$home" add orphan-ship "Ship without a worker record" --kind ship --repo sample --start >/dev/null
  run_captain "$home" hold orphan-ship "${FM_TEST_CALL[@]}" --reason "idle in-flight work" >/dev/null
  printf 'orphan-ship\tleft\t\n' | run_captain "$home" answers --source chat >/dev/null \
    || fail "the undeclared answer on worker-less in-flight work failed"
  assert_contains "$(tasks_in "$home" show orphan-ship --full)" "state: in_flight" \
    "missing worker metadata let an undeclared answer complete in-flight work"

  # Question-only calls still close: one minted by hold, and a legacy row that
  # carries ship kind and a work-like title but was never dispatched.
  run_captain "$home" hold pure-question "${FM_TEST_CALL[@]}" --title "Choose the route" \
    --reason "route choice" --repo sample >/dev/null || fail "could not mint the question-only call"
  tasks_in "$home" add legacy-question "Ship the fork or stay local" --kind ship --repo sample >/dev/null
  run_captain "$home" hold legacy-question "${FM_TEST_CALL[@]}" --reason "legacy question row" >/dev/null
  printf 'pure-question\tleft\t\nlegacy-question\tright\t\n' | run_captain "$home" answers --source chat >/dev/null \
    || fail "undeclared answers on question-only calls failed"
  for id in pure-question legacy-question; do
    show=$(tasks_in "$home" show "$id" --full)
    assert_contains "$show" "state: done" "an undeclared answer did not close question-only call $id"
    assert_contains "$show" "Resolution mode: answered" "question-only call $id recorded the wrong close"
  done

  # Explicit choices keep their meaning on both sides of the lifecycle line.
  tasks_in "$home" add explicit-done "Explicitly closed work" --kind ship --repo sample --start >/dev/null
  run_captain "$home" hold explicit-done "${FM_TEST_CALL[@]}" --reason "explicit close" >/dev/null
  tasks_in "$home" add explicit-release "Explicitly released queued work" --kind ship --repo sample >/dev/null
  run_captain "$home" hold explicit-release "${FM_TEST_CALL[@]}" --reason "explicit release" >/dev/null
  printf 'explicit-done\tleft\t\tdone\nexplicit-release\tleft\t\trelease\n' \
    | run_captain "$home" answers --source board >/dev/null || fail "explicit close modes failed"
  assert_contains "$(tasks_in "$home" show explicit-done --full)" "state: done" \
    "an explicit done close on in-flight work did not complete it"
  show=$(tasks_in "$home" show explicit-release --full)
  assert_contains "$show" "state: queued" "an explicit release closed queued work"
  assert_contains "$show" "Resolution mode: released" "an explicit release recorded the wrong close"

  # The direct command: no flag still closes, --release-in-flight follows the
  # lifecycle state, and the two release flags are alternatives.
  printf 'Go ahead.\n' > "$home/go.txt"
  tasks_in "$home" add direct-flight "Direct in-flight answer" --kind ship --repo sample --start >/dev/null
  run_captain "$home" hold direct-flight "${FM_TEST_CALL[@]}" --reason "direct" >/dev/null
  if run_captain "$home" answer direct-flight --decision-file "$home/go.txt" --release --release-in-flight \
    > "$home/both.out" 2> "$home/both.err"; then
    fail "answer accepted both release flags"
  fi
  assert_grep "alternatives" "$home/both.err" "the double-flag refusal did not explain itself"
  run_captain "$home" answer direct-flight --decision-file "$home/go.txt" --release-in-flight >/dev/null \
    || fail "answer --release-in-flight failed on in-flight work"
  assert_contains "$(tasks_in "$home" show direct-flight --full)" "state: in_flight" \
    "answer --release-in-flight completed in-flight work"
  run_captain "$home" hold direct-question "${FM_TEST_CALL[@]}" --title "Direct question" \
    --reason "direct question" --repo sample >/dev/null
  run_captain "$home" answer direct-question --decision-file "$home/go.txt" --release-in-flight >/dev/null \
    || fail "answer --release-in-flight failed on a queued question"
  assert_contains "$(tasks_in "$home" show direct-question --full)" "state: done" \
    "answer --release-in-flight did not close a question that is not in flight"
  tasks_in "$home" add direct-close "Direct explicit close" --kind ship --repo sample --start >/dev/null
  run_captain "$home" hold direct-close "${FM_TEST_CALL[@]}" --reason "direct close" >/dev/null
  run_captain "$home" answer direct-close --decision-file "$home/go.txt" >/dev/null \
    || fail "a plain answer failed on in-flight work"
  assert_contains "$(tasks_in "$home" show direct-close --full)" "state: done" \
    "a plain answer, an explicit close, no longer completed its task"

  # A direct answer cannot finish a ship while its branch is not integrated.
  git init -q -b main "$home/project"
  git -C "$home/project" -c user.name=Test -c user.email=test@example.com commit -q --allow-empty -m base
  git -C "$home/project" checkout -q -b fm/unmerged
  git -C "$home/project" -c user.name=Test -c user.email=test@example.com commit -q --allow-empty -m work
  tasks_in "$home" add unmerged "Unintegrated work" --kind ship --repo sample --start >/dev/null
  printf 'kind=ship\nproject=%s\nbranch=fm/unmerged\n' "$home/project" > "$home/state/unmerged.meta"
  run_captain "$home" hold unmerged "${FM_TEST_CALL[@]}" --reason "choice" >/dev/null
  run_captain "$home" answer unmerged --decision-file "$home/go.txt" >/dev/null || fail "answer failed"
  assert_contains "$(tasks_in "$home" show unmerged --full)" "state: in_flight" "answer completed unintegrated work"

  # Preserved work remains open even after the worker metadata was removed.
  printf 'Preserved work: preserved-branch:fm/unmerged\n' > "$home/preserved.txt"
  tasks_in "$home" add preserved "Preserved work" --kind ship --repo sample >/dev/null
  tasks_in "$home" update preserved --body-file "$home/preserved.txt" >/dev/null
  run_captain "$home" hold preserved "${FM_TEST_CALL[@]}" --reason "choice" >/dev/null
  printf 'preserved\tcontinue\t\n' | run_captain "$home" answers --source chat >/dev/null || fail "preserved answer failed"
  assert_contains "$(tasks_in "$home" show preserved --full)" "state: queued" "answer completed preserved work"
  printf 'preserved\tcontinue\t\n' | run_captain "$home" answers --source chat >/dev/null || fail "preserved answer retry failed"

  git -C "$home/project" update-ref refs/heads/main refs/heads/fm/unmerged
  tasks_in "$home" add integrated "Integrated work" --kind ship --repo sample --start >/dev/null
  printf 'kind=ship\nproject=%s\nbranch=fm/unmerged\n' "$home/project" > "$home/state/integrated.meta"
  run_captain "$home" hold integrated "${FM_TEST_CALL[@]}" --reason "choice" >/dev/null
  run_captain "$home" answer integrated --decision-file "$home/go.txt" >/dev/null || fail "integrated answer failed"
  assert_contains "$(tasks_in "$home" show integrated --full)" "state: done" "answer did not close integrated work"

  # An interrupted release retries to the same release, never a close.
  tasks_in "$home" add flaky-ship "Interrupted release" --kind ship --repo sample --start >/dev/null
  run_captain "$home" hold flaky-ship "${FM_TEST_CALL[@]}" --reason "interrupted" >/dev/null
  cat > "$home/fakebin/tasks-axi" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = unhold ] && [ "${2:-}" = flaky-ship ] && [ ! -e "$FM_HOME/unhold-failed-once" ]; then
  : > "$FM_HOME/unhold-failed-once"
  exit 92
fi
exec "$REAL_TASKS_AXI" "$@"
EOF
  chmod +x "$home/fakebin/tasks-axi"
  if printf 'flaky-ship\tleft\t\n' | run_captain "$home" answers --source chat > "$home/flaky.out" 2>&1; then
    fail "the forced release failure reported success"
  fi
  printf 'flaky-ship\tleft\t\n' | run_captain "$home" answers --source chat >/dev/null \
    || fail "the interrupted undeclared release did not finish on retry"
  rm -f -- "$home/fakebin/tasks-axi"
  show=$(tasks_in "$home" show flaky-ship --full)
  assert_contains "$show" "state: in_flight" "the interrupted release retried into a close"
  assert_contains "$show" "held: no" "the interrupted release retry left the work held"
  assert_equals 1 "$(resolution_records_in "$home" flaky-ship)" "the release retry recorded the answer twice"
  pass "an answer with no declared close releases in-flight work and closes only question-only calls"
}

# The hold-set stamp must be durable before the captain hold becomes visible.
# A wrapper observes the real tasks-axi hold boundary, and a forced stamp-write
# failure proves the command never publishes the hold without its timestamp.
test_hold_stamp_precedes_hold_visibility() {
  local home show
  home=$(make_home hold-stamp-order)
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] sample-old-call - Existing old task (repo: sample) (kind: ship) (since 2026-01-01)
- [ ] sample-stamp-failure - Existing task whose stamp fails (repo: sample) (kind: ship) (since 2026-01-01)

## Done
EOF
  cat > "$home/fakebin/tasks-axi" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = update ] && [ "${2:-}" = sample-stamp-failure ]; then
  exit 92
fi
if [ "${1:-}" = hold ] && [ "${2:-}" = sample-old-call ]; then
  show=$("$REAL_TASKS_AXI" show "$2" --full) || exit 93
  printf '%s\n' "$show" | grep -F 'Captain hold set: 2026-07-14T12:00:00Z' >/dev/null || exit 94
  : > "$FM_HOME/hold-observed-after-stamp"
fi
exec "$REAL_TASKS_AXI" "$@"
EOF
  chmod +x "$home/fakebin/tasks-axi"

  FM_CAPTAIN_HOLD_NOW=2026-07-14T12:00:00Z run_captain "$home" hold sample-old-call "${FM_TEST_CALL[@]}" \
    --reason "captain route choice pending" >/dev/null \
    || fail "hold was published before its hold-set stamp"
  assert_present "$home/hold-observed-after-stamp" \
    "the tasks-axi hold boundary was not observed"
  show=$(tasks_in "$home" show sample-old-call --full)
  assert_contains "$show" "hold_kind: captain" "the stamped task was not captain-held"
  assert_contains "$show" "Captain hold set: 2026-07-14T12:00:00Z" \
    "the visible captain hold lost its timestamp"

  if FM_CAPTAIN_HOLD_NOW=2026-07-14T12:00:00Z run_captain "$home" hold sample-stamp-failure "${FM_TEST_CALL[@]}" \
    --reason "captain route choice pending" > "$home/stamp-failure.out" 2> "$home/stamp-failure.err"; then
    fail "hold succeeded after its timestamp update failed"
  fi
  show=$(tasks_in "$home" show sample-stamp-failure --full)
  assert_contains "$show" "held: no" "a failed timestamp update still published the hold"
  assert_contains "$show" 'hold_kind: "-"' "a failed timestamp update retained captain-hold provenance"
  pass "captain holds become visible only after their hold-set timestamp is durable"
}

test_interrupted_answer_preserves_hold_age() {
  local home snap show
  home=$(make_home interrupted-answer-age)
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] sample-interrupted-call - Existing old task (repo: sample) (kind: ship) (since 2026-01-01)

## Done
EOF
  FM_CAPTAIN_HOLD_NOW=2026-07-14T12:00:00Z run_captain "$home" hold sample-interrupted-call "${FM_TEST_CALL[@]}" \
    --reason "captain route choice pending" >/dev/null \
    || fail "could not hold the interrupted-answer fixture"
  printf 'Not urgent in the historical answer.\n' > "$home/interrupted-answer.txt"
  mkdir -p "$home/at-close"
  cat > "$home/fakebin/tasks-axi" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = done ] && [ "${2:-}" = sample-interrupted-call ] \
  && [ ! -e "$FM_HOME/close-failed-once" ]; then
  cp "$FM_HOME/data/backlog.md" "$FM_HOME/at-close/backlog.md" || exit 93
  : > "$FM_HOME/close-failed-once"
  exit 92
fi
if [ "${1:-}" = update ] && [ "${2:-}" = sample-interrupted-call ] \
  && [ ! -e "$FM_HOME/normalize-failed-once" ]; then
  state=$("$REAL_TASKS_AXI" show "$2" --full | sed -n 's/^  state: //p' | head -1)
  if [ "$state" = done ]; then
    : > "$FM_HOME/normalize-failed-once"
    exit 94
  fi
fi
exec "$REAL_TASKS_AXI" "$@"
EOF
  chmod +x "$home/fakebin/tasks-axi"

  if run_captain "$home" answer sample-interrupted-call \
    --decision-file "$home/interrupted-answer.txt" > "$home/answer.out" 2> "$home/answer.err"; then
    fail "the forced answer close failure reported success"
  fi
  snap=$(PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/at-close" FM_CONFIG_OVERRIDE="$home/config" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_SNAPSHOT_NOW=2026-07-14T12:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json) || fail "fleet snapshot failed at interrupted close boundary"
  printf '%s' "$snap" | jq -e '
    .backlog.records[] | select(.id == "sample-interrupted-call")
    | .captain_actionable == true
      and .hold_set == "2026-07-14T12:00:00Z"
      and .hold_age_days == 0
      and .hold_bucket == "live"
  ' >/dev/null || fail "an interrupted answer lost the fresh hold age basis: $snap"

  if run_captain "$home" answer sample-interrupted-call \
    --decision-file "$home/interrupted-answer.txt" > "$home/normalize.out" 2> "$home/normalize.err"; then
    fail "the forced post-close normalization failure reported success"
  fi
  show=$(tasks_in "$home" show sample-interrupted-call --full)
  assert_contains "$show" "state: done" "the normalization failure undid the successful close"
  run_captain "$home" answer sample-interrupted-call \
    --decision-file "$home/interrupted-answer.txt" >/dev/null \
    || fail "the closed answer could not normalize on retry"
  show=$(tasks_in "$home" show sample-interrupted-call --full)
  assert_contains "$show" 'body: "Resolution recorded by fm-captain-hold.' \
    "the matching done retry did not restore resolution-first body ordering"
  pass "an interrupted answer preserves its hold age until close retry"
}

# Deferral is a date, not a live card: hold --until keeps the task out of
# captain_actionable until due, tasks-axi's own date-gate expiry keeps the task
# answerable, and Bearings renders the wait as a dated gate.
test_deferral_leaves_captains_call_until_due() {
  local home json snap show
  home=$(make_home deferral)
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] sample-existing-call - Decide an existing sample task (repo: sample) (kind: captain) (since 2026-06-01)
- [ ] sample-near-marker - Decide a deferred sample route (repo: sample) (kind: captain) (since 2026-07-14) (hold: choose the sample route) (hold-kind: captain)
  Captain hold set: 2026-07-14T12:00:00Z
  abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij abcdefghij DEFERRED
- [ ] sample-late-marker - Decide a documented sample route (repo: sample) (kind: captain) (since 2026-07-14) (hold: choose the sample route) (hold-kind: captain)
  This deliberately long decision context fills the bounded display excerpt without changing the durable classification contract. Additional synthetic context keeps extending the body beyond that display boundary while remaining ordinary task prose. More synthetic context places the presentation marker after the excerpt cutoff. DEFERRED

## Done
EOF
  FM_CAPTAIN_HOLD_NOW=2026-07-14T12:00:00Z run_captain "$home" hold sample-existing-call "${FM_TEST_CALL[@]}" \
    --reason "captain choice on existing work" >/dev/null \
    || fail "could not hold the existing task"
  FM_CAPTAIN_HOLD_NOW=2026-07-20T12:00:00Z run_captain "$home" hold sample-existing-call "${FM_TEST_CALL[@]}" \
    --reason "captain choice on existing work" >/dev/null \
    || fail "could not repeat the existing task hold"
  run_captain "$home" hold sample-later-call "${FM_TEST_CALL[@]}" --title "Revisit the sample plan" \
    --reason "captain deferred revisit later" --repo sample --until 2026-08-01 >/dev/null \
    || fail "could not register the deferred captain call"
  run_captain "$home" hold sample-now-call "${FM_TEST_CALL[@]}" --title "Decide the sample cut" \
    --reason "captain cut choice pending" --repo sample >/dev/null \
    || fail "could not register the live captain call"
  if run_captain "$home" hold sample-bad-date "${FM_TEST_CALL[@]}" --title "Bad date" \
    --reason "captain choice" --until 2026-8-1 > "$home/bad-date.out" 2> "$home/bad-date.err"; then
    fail "hold accepted a malformed --until date"
  fi

  snap=$(PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_SNAPSHOT_NOW=2026-07-14T12:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json) || fail "fleet snapshot failed"
  printf '%s' "$snap" | jq -e '
    ([.backlog.records[] | select(.id == "sample-later-call")][0]) as $later
    | ([.backlog.records[] | select(.id == "sample-now-call")][0]) as $now
    | ([.backlog.records[] | select(.id == "sample-existing-call")][0]) as $existing
    | $later.captain_actionable == false and $later.hold_until == "2026-08-01"
      and $now.captain_actionable == true and $now.hold_until == null
      and $existing.since == "2026-06-01" and $existing.hold_set == "2026-07-14T12:00:00Z"
      and $existing.hold_age_days == 0 and $existing.hold_bucket == "live"
      and ([.backlog.records[] | select(.id == "sample-near-marker")][0].hold_bucket == "live")
      and ([.backlog.records[] | select(.id == "sample-late-marker")][0].hold_bucket == "live")
      and ($later.title | contains("hold-until") | not)
  ' >/dev/null || fail "the due gate, hold-set age, or hold-until parsing is wrong: $snap"

  json=$(run_bearings "$home") || fail "Bearings failed with a deferred call"
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.id == "sample-now-call"))
      and (.decisions_open | any(.id == "sample-existing-call"))
      and (.decisions_open | any(.id == "sample-later-call") | not)
      and (.gates | any(.id == "sample-later-call" and (.reason | startswith("until 2026-08-01"))))
  ' >/dev/null || fail "the deferred call did not render as a dated gate: $json"

  # On its date the call is due again - and still answerable even though
  # tasks-axi reports the expired hold as no longer held.
  snap=$(PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_SNAPSHOT_NOW=2026-08-01T12:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json) || fail "fleet snapshot failed at the due date"
  printf '%s' "$snap" | jq -e '
    ([.backlog.records[] | select(.id == "sample-later-call")][0]) as $later
    | ([.backlog.records[] | select(.id == "sample-existing-call")][0]) as $existing
    | $later.captain_actionable == true
      and $existing.hold_age_days == 18 and $existing.hold_bucket == "aged"
  ' >/dev/null || fail "a due deferral did not resurface or a stamped hold did not age from its hold date"
  show=$(tasks_in "$home" show sample-later-call --full)
  assert_contains "$show" "hold_kind: captain" "the expired deferral lost its captain-hold annotations"
  printf 'Answered on the due date.\n' > "$home/due.txt"
  run_captain "$home" answer sample-later-call --decision-file "$home/due.txt" >/dev/null \
    || fail "an expired deferral was not answerable"
  pass "a deferred captain call leaves the live Captain's Call until its date and stays answerable"
}

# The recorded-answer guard survives an out-of-band close: a bare tasks-axi done
# fails verify until answer records the captain's word, and an ordinary finished
# task can never be dressed up as an answered captain call.
test_out_of_band_close_is_recordable() {
  local home id show
  home=$(make_home out-of-band)
  id=sample-fullrun-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Investigate the sample full run" --kind scout --repo sample --start >/dev/null \
    || fail "could not create out-of-band origin"
  write_origin_meta "$home" "$id"
  printf 'done: report complete\n' > "$home/state/$id.status"
  printf '# Sample full run review\n\nOne captain choice remains.\n' > "$home/data/$id/report.md"
  run_captain "$home" hold sample-submission-call "${FM_TEST_CALL[@]}" --title "Choose the sample submission" \
    --reason "captain submission choice pending" --repo sample --origin "$id" >/dev/null \
    || fail "could not register the captain-held task"
  run_captain "$home" complete "$id" sample-submission-call >/dev/null \
    || fail "completion failed before the out-of-band close"

  tasks_in "$home" "done" sample-submission-call >/dev/null \
    || fail "could not reproduce the direct out-of-band close"
  if run_captain "$home" verify "$id" > "$home/broken-verify.out" 2> "$home/broken-verify.err"; then
    fail "verification passed a captain call closed with no recorded answer"
  fi
  if run_teardown "$home" "$id" > "$home/broken-teardown.out" 2> "$home/broken-teardown.err"; then
    fail "teardown proceeded while a captain call had no recorded answer"
  fi
  assert_present "$home/state/$id.meta" "refused teardown removed investigation metadata"

  printf 'Declined: do not submit the sample full run upstream.\n' > "$home/submission.txt"
  run_captain "$home" answer sample-submission-call --decision-file "$home/submission.txt" >/dev/null \
    || fail "answer could not record the missing captain decision on the closed task"
  show=$(tasks_in "$home" show sample-submission-call --full)
  assert_contains "$show" "state: done" "recording the answer reopened the closed task"
  assert_contains "$show" "Resolution mode: repaired" "the retroactive record did not name its path"
  assert_contains "$show" "Declined: do not submit the sample full run upstream." \
    "the retroactive record lost the captain decision text"
  run_captain "$home" verify "$id" >/dev/null \
    || fail "the recorded answer did not satisfy the completion gate"
  run_captain "$home" answer sample-submission-call --decision-file "$home/submission.txt" >/dev/null \
    || fail "identical retroactive retry was not idempotent"
  printf 'A different answer entirely.\n' > "$home/drifted.txt"
  if run_captain "$home" answer sample-submission-call --decision-file "$home/drifted.txt" \
    > "$home/drifted.out" 2> "$home/drifted.err"; then
    fail "a drifted retry overwrote the recorded captain decision"
  fi
  run_teardown "$home" "$id" >/dev/null 2> "$home/teardown.err" \
    || fail "teardown still refused after the answer was recorded: $(cat "$home/teardown.err")"

  # An ordinary finished task was never the captain's item; recording an
  # invented answer on it must be refused.
  tasks_in "$home" add sample-ordinary-work "Ordinary finished work" --kind ship --repo sample >/dev/null
  tasks_in "$home" "done" sample-ordinary-work >/dev/null
  printf 'An answer the captain never gave.\n' > "$home/invented.txt"
  if run_captain "$home" answer sample-ordinary-work --decision-file "$home/invented.txt" \
    > "$home/never-held.out" 2> "$home/never-held.err"; then
    fail "an ordinary finished task was dressed up as an answered captain call"
  fi
  assert_grep "never held for the captain" "$home/never-held.err" \
    "the refusal must say the task carries no captain-hold provenance"
  pass "an out-of-band close is recordable with the captain's word and nothing else"
}

# A post-teardown visual review completes against the surviving report and
# durable tasks, with no volatile task metadata and no second decision database.
test_scout_recommendation_requires_followup() {
  local home id
  home=$(make_home scout-followup)
  id=sample-followup-scout
  tasks_in "$home" add "$id" "Investigate the issue" --kind scout --repo sample --start >/dev/null
  write_origin_meta "$home" "$id"
  printf 'decisions_reviewed=1\nfollowups_reviewed=0\n' >> "$home/state/$id.meta"
  printf 'working: investigation complete\n' > "$home/state/$id.status"
  printf '# Report\n\nRecommendation: implement the fix.\n' > "$home/data/$id/report.md"
  if FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" bash "$ROOT/bin/fm-task-status.sh" "$id" "done" 'investigation complete' > "$home/status.out" 2> "$home/status.err"; then
    fail "scout declared done without a reviewed inventory"
  fi
  assert_grep 'inventory its recommendations' "$home/status.err" "done refusal must explain recovery"
  assert_no_grep '^done' "$home/state/$id.status" "refused done must not modify status"
  # Reproduce a historic completion written before the new guard.
  printf 'done: investigation complete\n' >> "$home/state/$id.status"
  if run_teardown "$home" "$id" > "$home/refused.out" 2> "$home/refused.err"; then
    fail "scout closed before its recommendation was routed"
  fi
  assert_grep 'recommended follow-ups' "$home/refused.err" "wrong refusal for unreviewed recommendation"
  if run_captain "$home" followups "$id" missing-fix > "$home/missing.out" 2> "$home/missing.err"; then
    fail "missing implementation task was accepted"
  fi
  tasks_in "$home" add sample-fix "Implement the fix" --kind ship --repo sample >/dev/null
  run_captain "$home" followups "$id" sample-fix >/dev/null || fail "existing implementation task was refused"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" bash "$ROOT/bin/fm-task-status.sh" "$id" "done" 'inventory recovered' > "$home/status.out" 2> "$home/status.err" || fail "reviewed inventory did not permit done"
  run_teardown "$home" "$id" > "$home/closed.out" 2> "$home/closed.err" \
    || fail "routed scout could not close: $(cat "$home/closed.err")"
  id=sample-no-recommendation
  tasks_in "$home" add "$id" "Investigate without follow-up" --kind scout --repo sample --start >/dev/null
  write_origin_meta "$home" "$id"
  run_captain "$home" followups "$id" --none >/dev/null || fail "empty inventory refused"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" bash "$ROOT/bin/fm-task-status.sh" "$id" "done" 'no recommendations' > "$home/none.out" 2> "$home/none.err" || fail "documented empty inventory did not permit done"
  pass "scout closes only after its recommendation has a task"
}

test_visual_review_uses_shared_completion_owner() {
  local home id json
  home=$(make_home visual-review)
  id=sample-board-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Review the sample board" --kind scout --repo sample --start >/dev/null
  write_origin_meta "$home" "$id"
  printf 'done: investigation complete\n' > "$home/state/$id.status"
  printf '# Sample board investigation\n\nThe initial findings need no captain choice.\n' > "$home/data/$id/report.md"
  run_captain "$home" complete "$id" --none >/dev/null \
    || fail "initial investigation could not pass the shared completion owner"
  run_teardown "$home" "$id" >/dev/null 2> "$home/visual-teardown.err" \
    || fail "completed investigation teardown failed: $(cat "$home/visual-teardown.err")"
  tasks_in "$home" "done" "$id" --report "data/$id/report.md" --keep 0 >/dev/null

  mkdir -p "$home/.lavish"
  printf '<html><body>Synthetic sample board</body></html>\n' > "$home/.lavish/sample-board.html"
  run_captain "$home" hold sample-layout-call "${FM_TEST_CALL[@]}" --title "Choose the sample layout" \
    --reason "captain layout choice pending" --repo sample --origin "$id" >/dev/null \
    || fail "post-teardown visual review could not use the shared hold owner"
  run_captain "$home" complete "$id" sample-layout-call >/dev/null \
    || fail "post-teardown visual review could not use the shared completion owner"
  json=$(run_bearings "$home") || fail "Bearings failed after the ended visual review"
  printf '%s' "$json" | jq -e '
    .decisions_open | any(.id == "sample-layout-call" and .verb == "captain-hold")
  ' >/dev/null || fail "ended visual review did not leave its durable Captain Call: $json"
  [ ! -e "$home/data/visual-review-decisions.json" ] \
    || fail "visual review created a second decision database"
  pass "ended visual review follows the same captain-hold completion owner"
}

test_none_inventory_and_resolved_prose_do_not_create_holds() {
  local home id json
  home=$(make_home no-false-holds)
  id=sample-resolved-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Review a resolved sample finding" --kind scout --repo sample --start >/dev/null
  write_origin_meta "$home" "$id"
  printf 'resolved [key=old-choice]: the sample choice was already recorded\ndone: report complete\n' \
    > "$home/state/$id.status"
  cat > "$home/data/$id/report.md" <<'EOF'
# Resolved sample finding

Decision record: the earlier choice is resolved.
The recommendation is informational and needs no captain action.
EOF
  run_captain "$home" complete "$id" --none >/dev/null \
    || fail "explicit no-call inventory failed"
  json=$(run_bearings "$home") || fail "Bearings failed for no-call inventory"
  printf '%s' "$json" | jq -e '
    (.decisions_open | any(.id | startswith("sample-resolved-review")) | not)
  ' >/dev/null || fail "resolved findings or decision-like prose created a false captain call: $json"
  pass "resolved findings and decision-like prose do not create captain-held tasks"
}

test_terminal_single_owner_status_decision_does_not_block_empty_inventory() {
  local home id open secondmate
  home=$(make_home stale-terminal-decision)
  id=sample-terminal-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Review a terminal sample finding" --kind scout --repo sample --start >/dev/null
  write_origin_meta "$home" "$id"
  printf 'blocked [key=access]: waiting\ndone: report complete\nnote: cleanup complete\n' \
    > "$home/state/$id.status"
  printf '# Terminal sample review\n\nNo unresolved captain choice remains.\n' > "$home/data/$id/report.md"
  open=$(bash -c '. "$1"; status_open_decisions "$2"' _ \
    "$ROOT/bin/fm-classify-lib.sh" "$home/state/$id.status")
  [ -z "$open" ] || fail "the shared fold retained a pre-terminal blocker"
  run_captain "$home" complete "$id" --none >/dev/null \
    || fail "terminal single-owner stale status decision blocked empty inventory completion"
  run_captain "$home" verify "$id" >/dev/null \
    || fail "terminal single-owner stale status decision blocked inventory verification"
  printf 'blocked [key=access]: reopened\nnote: more cleanup\n' >> "$home/state/$id.status"
  if run_captain "$home" complete "$id" --none > "$home/reopened.out" 2> "$home/reopened.err"; then
    fail "completion accepted a genuinely reopened post-terminal decision"
  fi
  if run_captain "$home" verify "$id" > "$home/reopened-verify.out" 2> "$home/reopened-verify.err"; then
    fail "verification accepted a genuinely reopened post-terminal decision"
  fi
  printf 'resolved [key=access]: answered\nfailed: investigation ended\nnote: final cleanup\n' >> "$home/state/$id.status"
  run_captain "$home" complete "$id" --none >/dev/null || fail "resolved reopening blocked completion"
  run_captain "$home" verify "$id" >/dev/null || fail "resolved reopening blocked verification"
  run_teardown "$home" "$id" >/dev/null 2> "$home/terminal-teardown.err" \
    || fail "terminal single-owner stale status decision blocked teardown: $(cat "$home/terminal-teardown.err")"

  secondmate=sample-secondmate
  write_origin_meta "$home" "$secondmate" secondmate
  printf 'blocked [key=route]: waiting\ndone: heartbeat complete\nnote: cleanup complete\n' \
    > "$home/state/$secondmate.status"
  if run_captain "$home" complete "$secondmate" --none \
    > "$home/secondmate-terminal.out" 2> "$home/secondmate-terminal.err"; then
    fail "secondmate terminal status decision was incorrectly cleared"
  fi
  pass "terminal single-owner stale status decisions do not block empty inventory"
}

test_secondmate_hold_stays_in_authoritative_home() {
  local parent mate fakebin origin json
  parent=$(make_home main-routing)
  mate="$TMP_ROOT/sample-mate-home"
  mkdir -p "$mate/data" "$mate/state" "$mate/config" "$mate/projects" "$mate/bin"
  fm_test_tasks_toml "$mate/.tasks.toml"
  printf '# Synthetic secondmate home\n' > "$mate/AGENTS.md"
  printf 'sample-mate\n' > "$mate/.fm-secondmate-home"
  # A seeded home always carries its parent binding; teardown delivers the
  # scout's final line through it before removing the record.
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$parent" \
    > "$mate/.fm-secondmate-parent"
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
  fakebin=$(fm_fakebin "$mate")
  fm_fake_exit0 "$fakebin" tmux treehouse no-mistakes gh gh-axi
  origin=sample-mate-review
  mkdir -p "$mate/data/$origin"
  tasks_in "$mate" add "$origin" "Investigate secondmate sample" --kind scout --repo sample --start >/dev/null
  write_origin_meta "$mate" "$origin"
  printf 'done: report and visual review complete\n' > "$mate/state/$origin.status"
  printf '# Sample secondmate review\n\nOne captain choice remains.\n' > "$mate/data/$origin/report.md"
  run_captain "$mate" hold sample-release-call "${FM_TEST_CALL[@]}" --title "Choose the sample release" \
    --reason "captain release choice pending" --repo sample --origin "$origin" >/dev/null \
    || fail "secondmate-owned hold creation failed"
  run_captain "$mate" complete "$origin" sample-release-call >/dev/null \
    || fail "secondmate-owned completion failed"
  # The parent registers the mate before its children are ever torn down;
  # teardown resolves that registration to deliver the scout's final line.
  printf -- '- sample-mate - synthetic scope (home: %s; scope: sample reviews; projects: sample; added 2026-07-14)\n' \
    "$mate" > "$parent/data/secondmates.md"
  fm_write_secondmate_meta "$parent/state/sample-mate.meta" "$mate" \
    "firstmate:fm-sample-mate" sample
  run_teardown "$mate" "$origin" >/dev/null 2> "$mate/teardown.err" \
    || fail "secondmate investigation teardown failed: $(cat "$mate/teardown.err")"
  tasks_in "$mate" "done" "$origin" --report "data/$origin/report.md" --keep 0 >/dev/null
  grep -Eq "^done \\[key=child-outcome-$origin-done-[0-9a-f]{8}\\] \\[at=[0-9]+\\]: child $origin done: report and visual review complete mode=scout report=data/$origin/report[.]md report=data/$origin/report[.]html$" \
    "$parent/state/sample-mate.status" \
    || fail "the scout's final line did not reach the parent at teardown"

  PATH="$mate/fakebin:$PATH" FM_HOME="$mate" "$ROOT/bin/fm-home-summary-refresh.sh" \
    || fail "the secondmate could not publish the pending decision"
  json=$(run_bearings "$parent") || fail "parent Bearings could not read the secondmate captain call"
  printf '%s' "$json" | jq -e '
    .decisions_open | any(.owner == "sample-mate" and .verb == "captain-hold"
      and (.id | endswith("sample-release-call")))
  ' >/dev/null || fail "secondmate captain call did not surface with authoritative owner: $json"
  assert_no_grep "sample-release-call" "$parent/data/backlog.md" "secondmate call leaked into the main backlog"
  assert_grep "sample-release-call" "$mate/data/backlog.md" "secondmate call left its authoritative backlog"
  pass "main-home and secondmate-home captain calls remain correctly routed"
}

# Inside a secondmate home a hold and its answer reach the parent channel from
# the script itself, keyed per hold occurrence, so a re-held task opens and
# closes a distinct parent decision and a retry never duplicates a line. A main
# home publishes nothing anywhere.
test_secondmate_home_publishes_holds_and_answers() {
  local parent mate fakebin channel decision out
  parent=$(make_home parent-channel)
  mate="$TMP_ROOT/channel-mate-home"
  mkdir -p "$mate/data" "$mate/state" "$mate/config" "$mate/projects"
  fm_test_tasks_toml "$mate/.tasks.toml"
  printf '# Synthetic secondmate home\n' > "$mate/AGENTS.md"
  printf 'channel-mate\n' > "$mate/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$parent" \
    > "$mate/.fm-secondmate-parent"
  cat > "$mate/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
  fakebin=$(fm_fakebin "$mate")
  fm_fake_exit0 "$fakebin" tmux treehouse no-mistakes gh gh-axi
  channel="$parent/state/channel-mate.status"
  decision="$mate/decision.txt"

  tasks_in "$mate" add quoted-record-call "Choose quoted record handling" --kind ship --repo sample \
    --body 'Documentation quote: Resolution recorded by fm-captain-hold.' >/dev/null \
    || fail "could not create quoted-record captain call"
  run_captain "$mate" hold quoted-record-call "${FM_TEST_CALL[@]}" --reason "quoted record choice pending" \
    --origin quoted-origin >/dev/null || fail "quoted-record hold failed"
  assert_grep 'needs-decision [key=captain-hold-quoted-record-call-1]: captain hold quoted-record-call: quoted record choice pending' \
    <(sed -E 's/ \[at=[0-9]+\]//' "$channel") "body prose was incorrectly counted as a resolution record"

  run_captain "$mate" hold mate-call "${FM_TEST_CALL[@]}" --title "Choose the mate release" \
    --reason "release choice pending" --repo sample >/dev/null \
    || fail "mate hold failed"
  assert_grep 'needs-decision [key=captain-hold-mate-call-1]: captain hold mate-call: release choice pending' \
    <(sed -E 's/ \[at=[0-9]+\]//' "$channel") "the mate's hold did not reach the parent channel"
  run_captain "$mate" hold mate-call "${FM_TEST_CALL[@]}" --reason "release choice pending" >/dev/null \
    || fail "repeated mate hold failed"
  [ "$(grep -c 'captain-hold-mate-call-1' "$channel")" = 1 ] \
    || fail "a repeated hold duplicated the parent decision: $(cat "$channel")"

  printf 'ship it later\n' > "$decision"
  run_captain "$mate" answer mate-call --decision-file "$decision" --release >/dev/null \
    || fail "mate release answer failed"
  assert_grep 'resolved [key=captain-hold-mate-call-1]: captain hold mate-call: released' \
    <(sed -E 's/ \[at=[0-9]+\]//' "$channel") "the released answer did not close the parent decision"

  run_captain "$mate" hold mate-call "${FM_TEST_CALL[@]}" --reason "second release choice" >/dev/null \
    || fail "re-hold after release failed"
  assert_grep 'needs-decision [key=captain-hold-mate-call-2]: captain hold mate-call: second release choice' \
    <(sed -E 's/ \[at=[0-9]+\]//' "$channel") "a re-held task did not open a distinct parent decision"
  printf 'ship it\n' > "$decision"
  run_captain "$mate" answer mate-call --decision-file "$decision" >/dev/null \
    || fail "mate close answer failed"
  assert_grep 'resolved [key=captain-hold-mate-call-2]: captain hold mate-call: answered' \
    <(sed -E 's/ \[at=[0-9]+\]//' "$channel") "the closing answer did not close the second parent decision"
  run_captain "$mate" answer mate-call --decision-file "$decision" >/dev/null \
    || fail "idempotent answer retry failed"
  [ "$(grep -c 'captain-hold-mate-call-2' "$channel")" = 2 ] \
    || fail "an answer retry duplicated a parent line: $(cat "$channel")"
  [ "$(grep -c 'captain-hold-mate-call' "$channel")" = 4 ] \
    || fail "unexpected parent channel contents: $(cat "$channel")"

  run_captain "$mate" hold batch-call "${FM_TEST_CALL[@]}" --title "Choose the batch release" \
    --reason "batch choice pending" --repo sample >/dev/null \
    || fail "batch hold failed"
  mv "$channel" "$channel.saved"
  mkdir "$channel"
  out=$(printf 'batch-call\tship now\t\n' \
    | run_captain "$mate" answers --source "batch retry fixture" 2>&1) \
    || fail "batch answer did not preserve its durable close: $out"
  printf '%s\n' "$out" | grep -Fq 'actionable:' \
    || fail "failed batch parent delivery was not actionable: $out"
  rmdir "$channel"
  mv "$channel.saved" "$channel"
  printf 'batch-call\tship now\t\n' \
    | run_captain "$mate" answers --source "batch retry fixture" >/dev/null \
    || fail "idempotent batch answer retry failed"
  [ "$(grep -c 'resolved \[key=captain-hold-batch-call-1\]' "$channel")" = 1 ] \
    || fail "batch retry did not restore exactly one parent resolution: $(cat "$channel")"

  run_captain "$parent" hold main-call "${FM_TEST_CALL[@]}" --title "Choose the main release" \
    --reason "main choice pending" --repo sample >/dev/null || fail "main hold failed"
  [ ! -e "$parent/state/parent-replies.status" ] || fail "a main home wrote a parent reply"
  assert_no_grep 'captain-hold-main-call' "$channel" "a main home's hold leaked onto a mate channel"
  pass "a secondmate home publishes each hold occurrence and its answer on the parent channel"
}

test_secondmate_reconcile_publishes_before_request_retirement() {
  local parent mate channel evidence out show rc request
  parent=$(make_home reconcile-parent-channel)
  mate=$(make_home reconcile-channel-mate)
  printf 'reconcile-channel-mate\n' > "$mate/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$parent" \
    > "$mate/.fm-secondmate-parent"
  channel="$parent/state/reconcile-channel-mate.status"
  evidence="$mate/reconcile-evidence.txt"

  tasks_in "$mate" add reconcile-channel-call "Verify the mate call" --kind ship --repo sample >/dev/null \
    || fail "could not create the reconcile channel call"
  run_captain "$mate" hold reconcile-channel-call "${FM_TEST_CALL[@]}" --reason "verify current release state" >/dev/null \
    || fail "could not hold the reconcile channel call"
  request_reconciles "$mate" reconcile-board reconcile-channel-call \
    || fail "could not request the channel reconciliation"
  printf 'The release has already landed.\n' > "$evidence"
  request="$mate/state/reconcile-requests/reconcile-channel-call.request"

  chmod 0500 "$mate/state/reconcile-requests"
  set +e
  out=$(run_captain "$mate" reconcile close reconcile-channel-call \
    --evidence-file "$evidence" 2>&1)
  rc=$?
  set -e
  chmod 0700 "$mate/state/reconcile-requests"
  [ "$rc" -ne 0 ] || fail "failed reconcile request retirement reported success"
  assert_contains "$out" "reconcile-channel-call" \
    "the reconcile retirement failure did not name its task: $out"
  show=$(tasks_in "$mate" show reconcile-channel-call --full)
  assert_contains "$show" "state: done" "request retirement failure reversed the reconciled close"
  assert_contains "$show" "Resolution mode: reconciled" \
    "request retirement failure lost the reconciled resolution mode"
  [ -f "$request" ] || fail "the request retired despite its forced retirement failure"
  [ "$(grep -c 'resolved \[key=captain-hold-reconcile-channel-call-1\]: captain hold reconcile-channel-call: reconciled' \
    <(sed -E 's/ \[at=[0-9]+\]//' "$channel"))" -eq 1 ] \
    || fail "the parent resolution was not published before retirement failed: $(cat "$channel")"

  run_captain "$mate" reconcile close reconcile-channel-call --evidence-file "$evidence" >/dev/null \
    || fail "the closed reconciliation could not finish publication and retirement"
  [ ! -e "$request" ] || fail "the retry did not retire the published reconcile request"
  [ "$(grep -c 'resolved \[key=captain-hold-reconcile-channel-call-1\]: captain hold reconcile-channel-call: reconciled' \
    <(sed -E 's/ \[at=[0-9]+\]//' "$channel"))" -eq 1 ] \
    || fail "the reconciliation retry duplicated or changed its parent resolution: $(cat "$channel")"
  tasks_in "$mate" add answer-channel-call "Answer the mate call" --kind ship --repo sample >/dev/null \
    || fail "could not create the normal-answer channel call"
  run_captain "$mate" hold answer-channel-call "${FM_TEST_CALL[@]}" --reason "captain answer needed" >/dev/null \
    || fail "could not hold the normal-answer channel call"
  request_reconciles "$mate" reconcile-board answer-channel-call \
    || fail "could not create the normal-answer retry trigger"
  printf 'Proceed with the release.\n' > "$mate/answer.txt"
  request="$mate/state/reconcile-requests/answer-channel-call.request"
  chmod 0500 "$mate/state/reconcile-requests"
  set +e
  out=$(run_captain "$mate" answer answer-channel-call --decision-file "$mate/answer.txt" 2>&1)
  rc=$?
  set -e
  chmod 0700 "$mate/state/reconcile-requests"
  [ "$rc" -ne 0 ] || fail "failed normal-answer request retirement reported success"
  show=$(tasks_in "$mate" show answer-channel-call --full)
  assert_contains "$show" "state: done" "request retirement failure reversed the captain answer"
  [ -f "$request" ] || fail "the normal-answer retry trigger retired after its forced failure"
  [ "$(grep -c 'resolved \[key=captain-hold-answer-channel-call-1\]: captain hold answer-channel-call: answered' \
    <(sed -E 's/ \[at=[0-9]+\]//' "$channel"))" -eq 1 ] \
    || fail "the normal answer did not publish before retirement failed: $(cat "$channel")"
  run_captain "$mate" answer answer-channel-call --decision-file "$mate/answer.txt" >/dev/null \
    || fail "the normal-answer retry could not finish request retirement"
  [ ! -e "$request" ] || fail "the normal-answer retry left its request pending"
  [ "$(grep -c 'resolved \[key=captain-hold-answer-channel-call-1\]: captain hold answer-channel-call: answered' \
    <(sed -E 's/ \[at=[0-9]+\]//' "$channel"))" -eq 1 ] \
    || fail "the normal-answer retry duplicated its parent resolution: $(cat "$channel")"
  pass "secondmate resolutions publish before retiring durable retry triggers"
}

# The one keyed-answer intake, fed through the real process-event runner by a
# fixture channel that knows nothing about captain holds: task-id keys close at
# answer time, a card-declared release mode frees held work, freeform prose can
# forge nothing, and a replayed capture is idempotent.
test_bound_channel_answers_close_at_answer_time() {
  local home id sid artifact result out show rc
  home=$(make_home channel-answer-closure)
  id=sample-eval-proposal
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Propose sample eval changes" --kind scout --repo sample --start >/dev/null \
    || fail "could not create the review origin"
  write_origin_meta "$home" "$id"
  printf 'done: proposal deck ready for the captain\n' > "$home/state/$id.status"
  printf '# Sample eval proposal\n\nThree captain choices remain.\n' > "$home/data/$id/report.md"
  run_captain "$home" hold sample-membership-call "${FM_TEST_CALL[@]}" --title "Captain call: membership" \
    --reason "captain membership choice pending" --repo sample --origin "$id" >/dev/null
  run_captain "$home" hold sample-headline-call "${FM_TEST_CALL[@]}" --title "Captain call: headline" \
    --reason "captain headline choice pending" --repo sample --origin "$id" >/dev/null
  run_captain "$home" hold sample-forged-call "${FM_TEST_CALL[@]}" --title "Captain call: forged" \
    --reason "captain forged choice pending" --repo sample --origin "$id" >/dev/null
  run_captain "$home" hold sample-invalid-close-call "${FM_TEST_CALL[@]}" --title "Captain call: invalid close" \
    --reason "captain close mode validation pending" --repo sample --origin "$id" >/dev/null
  run_captain "$home" hold sample-source-reconcile "${FM_TEST_CALL[@]}" --title "Captain call: reconcile" \
    --reason "captain re-check pending" --repo sample --origin "$id" >/dev/null
  run_captain "$home" hold sample-bare-reconcile "${FM_TEST_CALL[@]}" --title "Captain call: bare reconcile" \
    --reason "captain bare re-check pending" --repo sample --origin "$id" >/dev/null
  run_captain "$home" hold sample-old-shape "${FM_TEST_CALL[@]}" --title "Captain call: old board shape" \
    --reason "captain old board pending" --repo sample --origin "$id" >/dev/null
  run_captain "$home" hold sample-old-reconcile "${FM_TEST_CALL[@]}" --title "Captain call: old bare reconcile" \
    --reason "captain old bare reconcile pending" --repo sample --origin "$id" >/dev/null
  run_captain "$home" hold sample-old-reconcile-note "${FM_TEST_CALL[@]}" --title "Captain call: old annotated reconcile" \
    --reason "captain old annotated reconcile pending" --repo sample --origin "$id" >/dev/null
  tasks_in "$home" add sample-gated-work "Gated sample work" --kind ship --repo sample \
    --body 'Gated work plan.' >/dev/null
  run_captain "$home" hold sample-gated-work "${FM_TEST_CALL[@]}" --reason "captain go needed" >/dev/null
  run_captain "$home" complete "$id" \
    sample-membership-call sample-headline-call sample-forged-call sample-invalid-close-call \
    sample-source-reconcile sample-bare-reconcile sample-old-shape sample-old-reconcile \
    sample-old-reconcile-note sample-gated-work >/dev/null \
    || fail "completion failed for the deck's inventoried calls"

  artifact="$home/data/$id/review.html"
  printf '<h1>Sample eval proposal</h1>\n' > "$artifact"
  fm_fake_exit0 "$home/fakebin" lavish-axi
  sid=$(run_lavish "$home" source-id "$artifact") || fail "could not derive the review source id"
  run_captain "$home" bind "$sid" >/dev/null \
    || fail "could not bind the review source to the keyed-answer intake"
  [ "$(run_captain "$home" binding "$sid")" = "(any)" ] \
    || fail "the recorded binding did not resolve to the collapsed marker"
  run_lavish "$home" arm "$artifact" >/dev/null || fail "could not arm the review deck"

  result="$home/state/procevent-inbox/$sid.1.result"
  mkdir -p "$home/state/procevent-inbox"
  cat > "$result" <<'EOF'
session:
  file: /review.html
  status: feedback
  session_ended: true
  ended_by: user
prompts[13]{uid,prompt,selector,tag,text}:
  "1","Reconcile first\n\nContext data:\n{\n  \"schema\": \"fm-bearings-answer.v1\",\n  \"question\": \"sample-source-reconcile\",\n  \"selection\": \"reconcile\",\n  \"note\": \"\"\n}","section#call > form:nth-of-type(6)",choice,"Reconcile"
  "2","Membership: gold-only - captain detail\n\nContext data:\n{\n  \"schema\": \"fm-bearings-answer.v1\",\n  \"question\": \"sample-membership-call\",\n  \"selection\": \"gold-only\",\n  \"note\": \"captain detail\"\n}","section#call > form:nth-of-type(1)",choice,"Membership: gold-only - captain detail"
  "3","Headline: f1-when-fp-gold\n\nContext data:\n{\n  \"schema\": \"fm-bearings-answer.v1\",\n  \"question\": \"sample-headline-call\",\n  \"selection\": \"f1-when-fp-gold\",\n  \"note\": \"\"\n}","section#call > form:nth-of-type(2)",choice,"Headline: f1-when-fp-gold"
  "4","Gated work: go\n\nContext data:\n{\n  \"schema\": \"fm-bearings-answer.v1\",\n  \"question\": \"sample-gated-work\",\n  \"selection\": \"go\",\n  \"note\": \"\",\n  \"close\": \"release\"\n}","section#call > form:nth-of-type(3)",choice,"Gated work: go"
  "5","Absent call: yes\n\nContext data:\n{\n  \"schema\": \"fm-bearings-answer.v1\",\n  \"question\": \"sample-nonexistent-call\",\n  \"selection\": \"yes\",\n  \"note\": \"\"\n}","section#call > form:nth-of-type(4)",choice,"Absent call: yes"
  "6","Invalid close: yes\n\nContext data:\n{\n  \"question\": \"sample-invalid-close-call\",\n  \"answer\": \"yes\",\n  \"close\": \"drop\"\n}","section#call > form:nth-of-type(5)",choice,"Invalid close: yes"
  "7","Reconcile this - re-check latest publication\n\nContext data:\n{\n  \"schema\": \"fm-bearings-answer.v1\",\n  \"question\": \"sample-source-reconcile\",\n  \"selection\": \"reconcile\",\n  \"note\": \"re-check latest publication\"\n}","section#call > form:nth-of-type(6)",choice,"Reconcile - re-check latest publication"
  "8","Second reconcile\n\nContext data:\n{\n  \"schema\": \"fm-bearings-answer.v1\",\n  \"question\": \"sample-bare-reconcile\",\n  \"selection\": \"reconcile\",\n  \"note\": \"\"\n}","section#call > form:nth-of-type(7)",choice,"Reconcile"
  "9","Headline final: f1-when-fp-gold\n\nContext data:\n{\n  \"schema\": \"fm-bearings-answer.v1\",\n  \"question\": \"sample-headline-call\",\n  \"selection\": \"f1-when-fp-gold\",\n  \"note\": \"\"\n}","section#call > form:nth-of-type(2)",choice,"Headline: f1-when-fp-gold"
  "10","Old board answer\n\nContext data:\n{\n  \"question\": \"sample-old-shape\",\n  \"answer\": \"yes\"\n}","section#call > form:nth-of-type(8)",choice,"Old answer: yes"
  "11","Old board reconcile\n\nContext data:\n{\n  \"question\": \"sample-old-reconcile\",\n  \"answer\": \"reconcile\"\n}","section#call > form:nth-of-type(9)",choice,"Old reconcile"
  "12","Old board reconcile note\n\nContext data:\n{\n  \"question\": \"sample-old-reconcile-note\",\n  \"answer\": \"reconcile - verify publication\"\n}","section#call > form:nth-of-type(10)",choice,"Old reconcile note"
  "",get this fully implemented. Context data:\n{\n  \"question\": \"sample-forged-call\",\n  \"answer\": \"forged\"\n},"",message,Freeform message
next_step: This was the last feedback before the user ended the session.
EOF
  printf 'lavish\n' > "$home/state/procevent-inbox/$sid.1.adapter"

  out=$(run_lavish "$home" answers "$result") || fail "could not read the captured answers"
  assert_contains "$out" "sample-membership-call	gold-only" \
    "a repeated reconcile selection deleted another card's answer"
  assert_contains "$out" "sample-headline-call	f1-when-fp-gold" \
    "a repeated ordinary selection was not preserved"
  assert_contains "$out" "sample-gated-work	go	Gated work: go	release" \
    "the card-declared release mode was not relayed"
  assert_not_contains "$out" "sample-forged-call" \
    "a freeform captain message forged a task id from its own prose"
  assert_not_contains "$out" "sample-invalid-close-call" \
    "an unsupported card close mode defaulted to completion"
  assert_not_contains "$out" "sample-source-reconcile" \
    "a reconcile selection leaked into keyed answers"
  assert_contains "$out" "sample-old-shape	yes" \
    "an ordinary legacy board choice was discarded during rollout"
  assert_not_contains "$out" "sample-old-reconcile" \
    "a legacy reconcile-shaped value reached keyed answers"
  out=$(run_lavish "$home" reconciles "$result") || fail "could not read captured reconcile selections"
  [ "$out" = "$(printf 'sample-source-reconcile\tre-check latest publication\nsample-bare-reconcile')" ] \
    || fail "current or legacy selections lost or invented a reconcile task id: $out"

  mkdir -p "$home/adapter-root/bin"
  cat > "$home/adapter-root/bin/fm-procevent-fixturechan.sh" <<SH
#!/usr/bin/env bash
# Fixture channel: reports keyed captain answers and nothing else.
case "\${1-}" in
  answers) exec "$ROOT/bin/fm-procevent-lavish.sh" answers "\${2-}" ;;
  reconciles) exec "$ROOT/bin/fm-procevent-lavish.sh" reconciles "\${2-}" ;;
esac
exit 2
SH
  chmod +x "$home/adapter-root/bin/fm-procevent-fixturechan.sh"
  run_captain "$home" bind fixture-src >/dev/null \
    || fail "could not bind the fixture channel"
  PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$home/adapter-root" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    "$ROOT/bin/fm-procevent.sh" register fixturechan fixture-src -- cat "$result" >/dev/null \
    || fail "could not register the fixture channel source"
  PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$home/adapter-root" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROCEVENT_CLAIM_ROOT="$home/procevent-claims" \
    "$ROOT/bin/fm-procevent.sh" start fixture-src >/dev/null 2>&1
  assert_absent "$home/state/procevent-inbox/fixture-src.1.handled" \
    "feeding a captain answer retired the notification firstmate still needs"
  assert_present "$home/state/procevent-inbox/fixture-src.1.result" \
    "the fixture channel captured no result to feed"

  show=$(tasks_in "$home" show sample-membership-call --full)
  assert_contains "$show" "state: done" "capturing the captain's answer left the membership call open"
  assert_contains "$show" "Resolution mode: answered" "the membership call did not record its close path"
  assert_contains "$show" "Answer: gold-only" "the closed call did not record the captain's actual answer"
  assert_contains "$show" "captain detail" "the annotated normal answer lost the captain's note"
  show=$(tasks_in "$home" show sample-gated-work --full)
  assert_contains "$show" "state: queued" "the released work item did not stay queued"
  assert_contains "$show" "held: no" "the card-declared release did not lift the hold"
  assert_contains "$show" "Resolution mode: released" "the released work did not record its close path"
  assert_contains "$show" "Gated work plan." "the released work item lost its body"
  show=$(tasks_in "$home" show sample-forged-call --full)
  assert_contains "$show" "state: queued" "a forged key from freeform prose closed a captain call"
  show=$(tasks_in "$home" show sample-invalid-close-call --full)
  assert_contains "$show" "state: queued" "an unsupported card close mode closed a captain call"
  assert_contains "$show" "held: yes" "an unsupported card close mode released a captain call"
  out=$(run_captain "$home" reconcile list)
  assert_contains "$out" "sample-source-reconcile" \
    "the bound captured reconcile selection did not create a request"
  assert_contains "$out" "captain note: re-check latest publication" \
    "the annotated reconcile selection lost its note provenance"
  show=$(tasks_in "$home" show sample-old-shape --full)
  assert_contains "$show" "state: done" "an ordinary legacy board choice did not close its task"
  assert_contains "$show" "Resolution mode: answered" \
    "an ordinary legacy board choice did not use the keyed-answer intake"
  show=$(tasks_in "$home" show sample-old-reconcile --full)
  assert_contains "$show" "state: queued" "a bare legacy reconcile value closed its task"
  assert_contains "$show" "held: yes" "a bare legacy reconcile value released its task"
  show=$(tasks_in "$home" show sample-old-reconcile-note --full)
  assert_contains "$show" "state: queued" "an annotated legacy reconcile value closed its task"
  assert_contains "$show" "held: yes" "an annotated legacy reconcile value released its task"
  assert_not_contains "$out" "sample-old-reconcile" \
    "a legacy reconcile value created a generationless request"
  show=$(tasks_in "$home" show sample-bare-reconcile --full)
  assert_contains "$show" "state: queued" "a bare captured reconcile selection closed its task"
  assert_contains "$show" "held: yes" "a bare captured reconcile selection released its task"
  printf 'The captured call is moot.\n' > "$home/source-reconcile-evidence.txt"
  run_captain "$home" reconcile close sample-source-reconcile \
    --evidence-file "$home/source-reconcile-evidence.txt" >/dev/null \
    || fail "the annotated captured request did not authorize evidence-backed closure"
  run_captain "$home" reconcile close sample-bare-reconcile \
    --evidence-file "$home/source-reconcile-evidence.txt" >/dev/null \
    || fail "the bare captured request did not authorize evidence-backed closure"

  # Replaying the same capture is a no-op, not a rejected different decision. A
  # run that could not close every answered key still reports nonzero.
  set +e
  out=$(run_lavish "$home" answers "$result" \
    | run_captain "$home" answers --source "the captured result fixture-src sequence 1" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "a run that skipped a key reported success"
  assert_contains "$out" "closed: sample-membership-call" \
    "replaying an identical capture was not idempotent: $out"
  assert_contains "$out" "closed: sample-gated-work" \
    "replaying an identical released answer was not idempotent: $out"
  assert_contains "$out" "skipped: sample-nonexistent-call" \
    "a key naming no task was not reported as skipped: $out"

  printf 'Captain answered the forged call directly.\n' > "$home/forged.txt"
  run_captain "$home" answer sample-forged-call --decision-file "$home/forged.txt" >/dev/null \
    || fail "could not close the untouched call through the answer path"
  printf 'Captain answered the invalid-close call directly.\n' > "$home/invalid-close.txt"
  run_captain "$home" answer sample-invalid-close-call --decision-file "$home/invalid-close.txt" >/dev/null \
    || fail "could not close the invalid-close call through the answer path"
  run_captain "$home" answer sample-old-reconcile --decision-file "$home/invalid-close.txt" >/dev/null \
    || fail "could not deliberately close the bare legacy reconcile call"
  run_captain "$home" answer sample-old-reconcile-note --decision-file "$home/invalid-close.txt" >/dev/null \
    || fail "could not deliberately close the annotated legacy reconcile call"
  run_captain "$home" verify "$id" >/dev/null \
    || fail "answered calls did not satisfy the completion gate"
  pass "a bound channel's captured answers close their captain-held tasks at answer time"
}

# Answer-time closure is opt-in per source. A channel with no binding must behave
# exactly as it always did: capture, announce, close nothing.
# A reconcile is "go re-check reality", never the captain's answer. The value is
# reserved at the one keyed-answer intake, so no channel and no card-declared
# close mode can turn it into a close or a release, and the obligation to verify
# survives as a durable request instead of evaporating with the wake.
test_reconcile_requests_wake_the_owner_and_retry() {
  local home parent role out request before show rc count
  for role in main secondmate; do
    home=$(make_home "reconcile-owner-$role")
    if [ "$role" = secondmate ]; then
      parent=$(make_home reconcile-owner-parent)
      printf 'reconcile-owner-mate\n' > "$home/.fm-secondmate-home"
      printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$parent" > "$home/.fm-secondmate-parent"
    fi
    run_captain "$home" hold review-call "${FM_TEST_CALL[@]}" --title "Review current premise" --reason "premise needs review" --repo sample >/dev/null || fail "could not create $role hold"
    run_captain "$home" bind review-board >/dev/null || fail "could not bind $role source"
    printf 'review-call\tfirst note\n' | run_captain "$home" reconcile-requests --source-id review-board --source board >/dev/null || fail "$role reconcile failed"
    request="$home/state/reconcile-requests/review-call.request"
    assert_present "$request" "$role request not durable"
    count=$(awk -F '\t' '$3 == "check" && $4 == "captain-reconcile:review-call" {n++} END {print n+0}' "$home/state/.wake-queue" 2>/dev/null || true)
    [ "$count" = 1 ] || fail "$role reconcile did not publish exactly one owner wake (count=$count)"
    before=$(cat "$request")
    printf 'review-call\tchanged retry note\n' | run_captain "$home" reconcile-requests --source-id review-board --source retry >/dev/null || fail "$role retry failed"
    [ "$(cat "$request")" = "$before" ] || fail "retry changed original request"
    [ "$(wc -l < "$home/state/.wake-queue" | tr -d ' ')" = 1 ] || fail "retry duplicated owner wake"
    show=$(tasks_in "$home" show review-call --full)
    assert_contains "$show" 'held: yes' "reconcile released $role hold"
    assert_not_contains "$show" 'Resolution recorded by' "reconcile wrote a decision"
    # A filesystem failure on the queue append, including when run as root.
    mv "$home/state/.wake-queue" "$home/state/queue.saved"
    mkdir "$home/state/.wake-queue"
    out=$(printf 'review-call\n' | run_captain "$home" reconcile-requests --source-id review-board --source retry 2>&1) && rc=0 || rc=$?
    [ "$rc" -ne 0 ] || fail "append failure reported success"
    assert_contains "$out" 'owner wake failed; retry this request' "append failure hidden"
    [ "$(cat "$request")" = "$before" ] || fail "append failure lost request"
    rmdir "$home/state/.wake-queue"
    : > "$home/state/.wake-queue"
    printf 'review-call\n' | run_captain "$home" reconcile-requests --source-id review-board --source retry >/dev/null || fail "append recovery failed"
    [ "$(wc -l < "$home/state/.wake-queue" | tr -d ' ')" = 1 ] || fail "recovery duplicated pending wake"
    # Normal answers retain their own wake and retire the pending request.
    printf 'review-call\tproceed\tProceed\trelease\n' | run_captain "$home" answers --source board >/dev/null || fail "normal answer regressed"
    assert_absent "$request" "normal answer retained reconcile request"
    show=$(tasks_in "$home" show review-call --full)
    assert_contains "$show" 'held: no' "normal answer did not release"
    assert_contains "$(cat "$home/state/.wake-queue")" 'captain-answer:review-call:1' "normal answer lost wake"
    pass "$role reconcile wake, retry, changed note, failure/recovery and normal answer"
  done
}

test_reconcile_retry_after_public_ack() {
  local home before out err sequence generation show
  home=$(make_home reconcile-after-ack)
  run_captain "$home" hold review-call "${FM_TEST_CALL[@]}" --title "Review premise" --reason "premise needs review" --repo sample >/dev/null || fail "could not create ACK fixture hold"
  run_captain "$home" bind review-board >/dev/null || fail "could not bind ACK fixture source"
  printf 'review-call\tfirst note\n' | run_captain "$home" reconcile-requests --source-id review-board --source board >/dev/null || fail "could not create ACK fixture request"
  before=$(cat "$home/state/reconcile-requests/review-call.request")
  out="$home/drain.out"
  err="$home/drain.err"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    bash "$ROOT/bin/fm-wake-drain.sh" > "$out" 2> "$err" || fail "public drain failed"
  assert_contains "$(cat "$out")" 'check: captain-reconcile task=review-call' "drain did not present reconcile wake"
  sequence=$(fm_test_single_wake_sequence "$out")
  generation=$(fm_test_wake_generation "$err")
  [ -n "$sequence" ] && [ -n "$generation" ] || fail "drain omitted ACK boundary"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    bash "$ROOT/bin/fm-wake-drain.sh" --ack "$sequence" --recovery-generation "$generation" >/dev/null || fail "public ACK failed"
  [ ! -s "$home/state/.wake-queue" ] || fail "ACK did not consume reconcile wake"
  printf 'review-call\tchanged retry note\n' | run_captain "$home" reconcile-requests --source-id review-board --source retry >/dev/null || fail "retry after ACK failed"
  [ "$(cat "$home/state/reconcile-requests/review-call.request")" = "$before" ] || fail "ACK/retry changed original request"
  [ "$(awk -F '\t' '$3 == "check" && $4 == "captain-reconcile:review-call" {n++} END {print n+0}' "$home/state/.wake-queue")" = 1 ] || fail "retry after ACK did not publish exactly one wake"
  show=$(tasks_in "$home" show review-call --full)
  assert_contains "$show" 'held: yes' "ACK/retry released the hold"
  assert_not_contains "$show" 'Resolution recorded by' "ACK/retry recorded a decision"
  pass "public drain/ACK permits reconcile retry without changing the held request"
}

test_reconcile_never_closes_through_the_keyed_answer_intake() {
  local home out rc show list
  home=$(make_home reconcile-intake)
  tasks_in "$home" add sample-reconcile-call "Captain call: still current?" --repo sample >/dev/null \
    || fail "could not create the reconcile call"
  tasks_in "$home" add sample-reconcile-gated "Gated work" --repo sample >/dev/null \
    || fail "could not create the gated work item"
  run_captain "$home" hold sample-reconcile-call "${FM_TEST_CALL[@]}" --reason "is this still current?" >/dev/null \
    || fail "could not hold the reconcile call"
  run_captain "$home" hold sample-reconcile-gated "${FM_TEST_CALL[@]}" --reason "waiting on the captain" >/dev/null \
    || fail "could not hold the gated work item"

  set +e
  out=$(printf 'sample-reconcile-call\treconcile\tReconcile\n%s\n' \
    "$(printf 'sample-reconcile-gated\treconcile\tReconcile\trelease')" \
    | run_captain "$home" answers --source "captain chat" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "the shared answer intake accepted reconcile as an answer"
  assert_contains "$out" "refused: sample-reconcile-call" \
    "the shared intake did not visibly refuse reconcile: $out"
  case "$out" in
    *"closed: sample-reconcile"*) fail "a reconcile row closed a captain call: $out" ;;
  esac

  show=$(tasks_in "$home" show sample-reconcile-call --full)
  assert_contains "$show" "state: queued" "a reconcile row completed a captain call"
  assert_contains "$show" "held: yes" "a reconcile row released a captain call"
  case "$show" in
    *"Resolution recorded by"*) fail "a reconcile row wrote a resolution record" ;;
  esac
  show=$(tasks_in "$home" show sample-reconcile-gated --full)
  assert_contains "$show" "held: yes" "a release-mode reconcile row lifted a captain hold"

  list=$(run_captain "$home" reconcile list) || fail "could not list the reconcile requests"
  assert_contains "$list" "reconcile-requests: 0" \
    "the shared answer intake created a reconcile request: $list"
  set +e
  out=$(printf 'sample-reconcile-call\n' \
    | run_captain "$home" reconcile-requests --source-id unbound-src --source "captured board" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "an unbound captured source created a reconcile request"
  request_reconciles "$home" board-src sample-reconcile-call sample-reconcile-gated \
    || fail "the bound captured source did not create reconcile requests"
  list=$(run_captain "$home" reconcile list)
  assert_contains "$list" "sample-reconcile-call" "the reconcile obligation was not recorded durably: $list"
  assert_contains "$list" "reconcile-requests: 2" "the reconcile requests were not both recorded: $list"

  request_reconciles "$home" board-src sample-reconcile-call \
    || fail "replaying a captured reconcile selection failed"
  list=$(run_captain "$home" reconcile list)
  assert_contains "$list" "reconcile-requests: 2" "a replayed reconcile selection duplicated the obligation: $list"
  pass "only a bound captured source creates reconcile requests"
}

test_normal_answers_retire_pending_reconcile_requests() {
  local home list id
  home=$(make_home reconcile-normal-answer)
  for id in sample-direct-close sample-direct-release sample-keyed-close; do
    tasks_in "$home" add "$id" "Captain call $id" --repo sample >/dev/null
    run_captain "$home" hold "$id" "${FM_TEST_CALL[@]}" --reason "waiting for the captain" >/dev/null
  done
  request_reconciles "$home" board-src sample-direct-close sample-direct-release sample-keyed-close \
    || fail "could not create reconcile requests before normal answers"

  printf 'Captain said close.\n' > "$home/close.txt"
  printf 'Captain said release.\n' > "$home/release.txt"
  run_captain "$home" answer sample-direct-close --decision-file "$home/close.txt" >/dev/null \
    || fail "a direct close answer failed"
  run_captain "$home" answer sample-direct-release --decision-file "$home/release.txt" --release >/dev/null \
    || fail "a direct release answer failed"
  printf 'sample-keyed-close\tyes\tYes\n' \
    | run_captain "$home" answers --source "board sequence 2" >/dev/null \
    || fail "a keyed normal answer failed"
  list=$(run_captain "$home" reconcile list)
  assert_contains "$list" "reconcile-requests: 0" \
    "normal answers left stranded reconcile requests: $list"

  run_captain "$home" answer sample-direct-close --decision-file "$home/close.txt" >/dev/null \
    || fail "a direct close replay failed"
  run_captain "$home" answer sample-direct-release --decision-file "$home/release.txt" --release >/dev/null \
    || fail "a direct release replay failed"
  printf 'sample-keyed-close\tyes\tYes\n' \
    | run_captain "$home" answers --source "board sequence 2" >/dev/null \
    || fail "a keyed answer replay failed"
  list=$(run_captain "$home" reconcile list)
  assert_contains "$list" "reconcile-requests: 0" \
    "an idempotent normal-answer replay restored a reconcile request: $list"
  pass "normal answers and their replays retire reconcile requests"
}

# The two verification outcomes, and the honesty of the record each writes.
test_reconcile_closes_with_evidence_or_keeps_the_call_open() {
  local home show list rc out
  home=$(make_home reconcile-outcomes)
  tasks_in "$home" add sample-moot-call "Captain call: ship 0.1.37?" --repo sample >/dev/null
  tasks_in "$home" add sample-active-call "Captain call: which admission order?" --repo sample >/dev/null
  tasks_in "$home" add sample-mode-call "Captain call: verify replay mode?" --repo sample >/dev/null
  run_captain "$home" hold sample-moot-call "${FM_TEST_CALL[@]}" --reason "ship 0.1.37?" >/dev/null
  run_captain "$home" hold sample-active-call "${FM_TEST_CALL[@]}" --reason "which admission order?" >/dev/null
  run_captain "$home" hold sample-mode-call "${FM_TEST_CALL[@]}" --reason "verify replay mode?" >/dev/null
  printf '0.1.38 was published on 2026-09-05, so the 0.1.37 question is moot.\n' > "$home/evidence.txt"
  printf 'Still open: nothing has shipped and the choice is unchanged.\n' > "$home/note.txt"

  set +e
  out=$(run_captain "$home" reconcile close sample-moot-call --evidence-file "$home/evidence.txt" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "reconcile closed a call without a pending board request"
  assert_contains "$out" "no pending board-created reconcile request" \
    "the ungated close refusal did not name the missing board request: $out"
  set +e
  out=$(run_captain "$home" reconcile note sample-active-call --note-file "$home/note.txt" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "reconcile annotated a call without a pending board request"
  assert_contains "$out" "no pending board-created reconcile request" \
    "the ungated note refusal did not name the missing board request: $out"

  request_reconciles "$home" board-src sample-moot-call sample-active-call sample-mode-call \
    || fail "could not file the reconcile requests"

  set +e
  out=$(run_captain "$home" reconcile close sample-moot-call 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "a reconcile close was accepted with no evidence"
  assert_contains "$out" "evidence" "the refusal did not name the missing evidence: $out"

  cp "$home/state/reconcile-requests/sample-mode-call.request" "$home/mode-request.backup"
  run_captain "$home" answer sample-mode-call --decision-file "$home/evidence.txt" >/dev/null \
    || fail "could not record the normal answer for the mode fixture"
  cp "$home/mode-request.backup" "$home/state/reconcile-requests/sample-mode-call.request"
  set +e
  out=$(run_captain "$home" reconcile close sample-mode-call --evidence-file "$home/evidence.txt" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "a normal captain answer replayed as a reconciliation"
  assert_contains "$out" "was not closed by reconciliation" \
    "the reconcile replay refusal did not identify the incompatible resolution mode: $out"
  run_captain "$home" answer sample-mode-call --decision-file "$home/evidence.txt" >/dev/null \
    || fail "the normal answer replay did not retire its restored pending request"

  run_captain "$home" reconcile close sample-moot-call --evidence-file "$home/evidence.txt" >/dev/null \
    || fail "could not close the moot call with evidence"
  show=$(tasks_in "$home" show sample-moot-call --full)
  assert_contains "$show" "state: done" "the moot call did not close"
  assert_contains "$show" "Resolution mode: reconciled" "the moot call did not record how it closed"
  assert_contains "$show" "Reconciliation evidence:" "the moot call did not record the evidence"
  assert_contains "$show" "0.1.38 was published" "the recorded evidence was lost"
  case "$show" in
    *"Captain decision:"*) fail "a reconciled close was recorded as the captain's own words" ;;
  esac
  set +e
  out=$(run_captain "$home" answer sample-moot-call --decision-file "$home/evidence.txt" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "a reconciled resolution replayed as a captain answer"
  assert_contains "$out" "not a captain-answer replay" \
    "the answer replay refusal did not identify the incompatible resolution mode: $out"

  run_captain "$home" reconcile note sample-active-call --note-file "$home/note.txt" >/dev/null \
    || fail "could not annotate the still-active call"
  show=$(tasks_in "$home" show sample-active-call --full)
  assert_contains "$show" "state: queued" "annotating a still-active call closed it"
  assert_contains "$show" "held: yes" "annotating a still-active call released it"
  assert_contains "$show" "Captain hold reconciled:" "the re-check left no dated note"
  assert_contains "$show" "Still open: nothing has shipped" "the note body was lost"
  case "$show" in
    *"Resolution recorded by"*) fail "annotating a still-active call wrote a resolution record" ;;
  esac
  set +e
  out=$(run_captain "$home" reconcile note sample-active-call --note-file "$home/note.txt" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "a retired reconcile request appended a duplicate note"
  assert_contains "$out" "no pending board-created reconcile request" \
    "the duplicate-note refusal did not name the retired request: $out"

  printf 'sample-active-call\n' \
    | FM_CAPTAIN_HOLD_NOW=2026-09-07T06:00:00Z run_captain "$home" reconcile-requests \
        --source-id board-src --source "captured board result sequence 2" >/dev/null \
    || fail "could not create the second reconcile request"
  FM_CAPTAIN_HOLD_NOW=2026-09-07T06:01:00Z run_captain "$home" reconcile note sample-active-call \
    --note-file "$home/note.txt" >/dev/null \
    || fail "the second request with the same finding was not recorded"
  show=$(tasks_in "$home" show sample-active-call --full)
  [ "$(printf '%s\n' "$show" | grep -o 'Captain hold reconciled:' | wc -l | tr -d ' ')" -eq 2 ] \
    || fail "a later reconcile request with the same note did not append its own record"
  assert_contains "$show" "Captain hold reconciled: 2026-09-07T06:01:00Z" \
    "the second reconcile request lost its own dated note"

  list=$(run_captain "$home" reconcile list)
  assert_contains "$list" "reconcile-requests: 0" "the verified requests were not retired: $list"
  pass "reconcile closes a moot call with evidence and keeps an active one open with a note"
}

test_reconcile_outcomes_retry_partial_failures_once() {
  local home out show list rc
  home=$(make_home reconcile-partial-retry)
  tasks_in "$home" add sample-reconcile-close-retry "Close retry" --repo sample >/dev/null
  tasks_in "$home" add sample-reconcile-note-retry "Note retry" --repo sample >/dev/null
  tasks_in "$home" add sample-reconcile-retire-retry "Retire retry" --repo sample >/dev/null
  tasks_in "$home" add sample-reconcile-close-retire "Close retire" --repo sample >/dev/null
  tasks_in "$home" add sample-answer-retire "Answer retire" --repo sample >/dev/null
  run_captain "$home" hold sample-reconcile-close-retry "${FM_TEST_CALL[@]}" --reason "verify close" >/dev/null
  run_captain "$home" hold sample-reconcile-note-retry "${FM_TEST_CALL[@]}" --reason "verify note" >/dev/null
  run_captain "$home" hold sample-reconcile-retire-retry "${FM_TEST_CALL[@]}" --reason "verify retire" >/dev/null
  run_captain "$home" hold sample-reconcile-close-retire "${FM_TEST_CALL[@]}" --reason "verify close retirement" >/dev/null
  run_captain "$home" hold sample-answer-retire "${FM_TEST_CALL[@]}" --reason "verify answer retirement" >/dev/null
  request_reconciles "$home" board-src sample-reconcile-close-retry sample-reconcile-note-retry \
    sample-reconcile-retire-retry sample-reconcile-close-retire sample-answer-retire \
    || fail "could not create partial-retry requests"
  printf 'Verified moot.\n' > "$home/retry-evidence.txt"
  printf 'Verified active.\n' > "$home/retry-note.txt"
  printf 'Verified retirement retry.\n' > "$home/retry-retire-note.txt"
  printf 'Verified close retirement.\n' > "$home/close-retire-evidence.txt"
  printf 'Captain answered despite retirement failure.\n' > "$home/answer-retire.txt"
  cat > "$home/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = done ] && [ "${2:-}" = sample-reconcile-close-retry ] \
  && [ ! -e "$FM_HOME/reconcile-close-failed" ]; then
  : > "$FM_HOME/reconcile-close-failed"
  exit 92
fi
if [ "${1:-}" = update ] && [ "${2:-}" = sample-reconcile-note-retry ]; then
  "$REAL_TASKS_AXI" "$@" || exit $?
  : > "$FM_HOME/reconcile-note-updated"
  exit 0
fi
if [ "${1:-}" = show ] && [ "${2:-}" = sample-reconcile-note-retry ] \
  && [ -e "$FM_HOME/reconcile-note-updated" ] && [ ! -e "$FM_HOME/reconcile-note-show-failed" ]; then
  : > "$FM_HOME/reconcile-note-show-failed"
  exit 93
fi
exec "$REAL_TASKS_AXI" "$@"
SH
  chmod +x "$home/fakebin/tasks-axi"

  set +e
  out=$(run_captain "$home" reconcile close sample-reconcile-close-retry \
    --evidence-file "$home/retry-evidence.txt" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "the forced reconcile close failure reported success"
  run_captain "$home" reconcile close sample-reconcile-close-retry \
    --evidence-file "$home/retry-evidence.txt" >/dev/null \
    || fail "reconcile close did not recover from its partial failure"
  show=$(tasks_in "$home" show sample-reconcile-close-retry --full)
  [ "$(printf '%s\n' "$show" | grep -c 'Resolution mode: reconciled')" -eq 1 ] \
    || fail "reconcile close duplicated its resolution record on retry"

  set +e
  out=$(run_captain "$home" reconcile note sample-reconcile-note-retry \
    --note-file "$home/retry-note.txt" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "the forced post-note probe failure reported success"
  set +e
  out=$(run_captain "$home" reconcile note sample-reconcile-note-retry \
    --note-file "$home/retry-note.txt" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "a note retry succeeded after the request was retired"
  show=$(tasks_in "$home" show sample-reconcile-note-retry --full)
  [ "$(printf '%s\n' "$show" | grep -c 'Captain hold reconciled:')" -eq 1 ] \
    || fail "reconcile note duplicated its durable annotation"

  chmod 0500 "$home/state/reconcile-requests"
  set +e
  out=$(run_captain "$home" reconcile close sample-reconcile-close-retire \
    --evidence-file "$home/close-retire-evidence.txt" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "a failed close request retirement reported success"
  assert_contains "$out" "sample-reconcile-close-retire" \
    "the close retirement failure did not name its task: $out"
  list=$(run_captain "$home" reconcile list)
  assert_contains "$list" "sample-reconcile-close-retire" \
    "the failed close retirement hid its pending request"
  chmod 0700 "$home/state/reconcile-requests"
  run_captain "$home" reconcile close sample-reconcile-close-retire \
    --evidence-file "$home/close-retire-evidence.txt" >/dev/null \
    || fail "the closed reconciliation could not finish request retirement"

  chmod 0500 "$home/state/reconcile-requests"
  set +e
  out=$(run_captain "$home" answer sample-answer-retire \
    --decision-file "$home/answer-retire.txt" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "a failed answer-boundary retirement reported success"
  show=$(tasks_in "$home" show sample-answer-retire --full)
  assert_contains "$show" "state: done" "retirement failure reversed the durable captain answer"
  assert_contains "$show" "Captain answered despite retirement failure" \
    "retirement failure lost the durable captain answer"
  chmod 0700 "$home/state/reconcile-requests"
  run_captain "$home" answer sample-answer-retire --decision-file "$home/answer-retire.txt" >/dev/null \
    || fail "the answer replay could not finish request retirement"

  chmod 0500 "$home/state/reconcile-requests"
  set +e
  out=$(run_captain "$home" reconcile note sample-reconcile-retire-retry \
    --note-file "$home/retry-retire-note.txt" 2>&1)
  rc=$?
  set -e
  chmod 0700 "$home/state/reconcile-requests"
  [ "$rc" -ne 0 ] || fail "a failed request retirement reported note success"
  assert_not_contains "$out" "still-open:" "failed retirement reported a successful outcome"
  run_captain "$home" reconcile note sample-reconcile-retire-retry \
    --note-file "$home/retry-retire-note.txt" >/dev/null \
    || fail "the applied note could not finish request retirement on retry"
  show=$(tasks_in "$home" show sample-reconcile-retire-retry --full)
  [ "$(printf '%s\n' "$show" | grep -c 'Captain hold reconciled:')" -eq 1 ] \
    || fail "failed request retirement duplicated the reconcile note"
  list=$(run_captain "$home" reconcile list)
  assert_contains "$list" "reconcile-requests: 0" "partial retries left a reconcile request pending"
  pass "reconcile outcomes apply durable mutations once across partial failures"
}

test_unbound_source_closes_no_hold() {
  local home id sid artifact result out show rc
  home=$(make_home lavish-unbound)
  id=sample-unbound-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Review sample without binding" --kind scout --repo sample --start >/dev/null \
    || fail "could not create the unbound origin"
  write_origin_meta "$home" "$id"
  printf 'done: deck ready\n' > "$home/state/$id.status"
  printf '# Unbound review\n\nOne captain choice remains.\n' > "$home/data/$id/report.md"
  run_captain "$home" hold sample-only-call "${FM_TEST_CALL[@]}" --title "Captain call: only choice" \
    --reason "captain only choice pending" --repo sample --origin "$id" >/dev/null \
    || fail "could not register the unbound call"

  artifact="$home/data/$id/review.html"
  printf '<h1>Unbound</h1>\n' > "$artifact"
  fm_fake_exit0 "$home/fakebin" lavish-axi
  sid=$(run_lavish "$home" source-id "$artifact") || fail "could not derive the unbound source id"
  run_procevent "$home" register lavish "$sid" -- "$home/fakebin/lavish-axi" >/dev/null \
    || fail "could not register the unbound review"

  result="$home/state/procevent-inbox/$sid.1.result"
  mkdir -p "$home/state/procevent-inbox"
  cat > "$result" <<'EOF'
session:
  file: /review.html
  status: feedback
prompts[1]{uid,prompt,selector,tag,text}:
  "2","Only choice: yes\n\nContext data:\n{\n  \"question\": \"sample-only-call\",\n  \"answer\": \"yes\"\n}","form",choice,"Only choice: yes"
EOF
  set +e
  out=$(run_captain "$home" binding "$sid" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "an unbound source reported a binding"
  [ -z "$out" ] || fail "an unbound source printed a binding: $out"
  show=$(tasks_in "$home" show sample-only-call --full)
  assert_contains "$show" "state: queued" "an unbound review closed a captain call"
  assert_contains "$show" "held: yes" "an unbound review released a captain call"
  pass "a channel source with no decision binding closes nothing"
}

# Everything a pre-collapse install already has keeps working: composed
# identities through the shim, short decision keys in recorded metadata, a
# concrete-origin binding, and the chat fallback for old rows.
test_legacy_identities_keep_working() {
  local home id hold out show legacy_text legacy_digest old_hold
  home=$(make_home legacy-compat)
  id=sample-legacy-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Legacy-shaped review" --kind scout --repo sample --start >/dev/null
  write_origin_meta "$home" "$id"
  printf 'done: report complete\n' > "$home/state/$id.status"
  printf '# Legacy review\n\nTwo captain choices remain.\n' > "$home/data/$id/report.md"

  hold=$(run_shim "$home" id "$id" pick-one)
  [ "$hold" = "$id-decision-pick-one" ] || fail "the shim identity was not deterministic: $hold"
  out=$(run_shim "$home" hold "$id" pick-one "${FM_TEST_CALL[@]}" \
    --title "Pick one" --reason "captain choice pending" --repo sample) \
    || fail "the shim hold path failed"
  [ "$out" = "$hold" ] || fail "the shim hold did not print the composed identity: $out"
  run_shim "$home" hold "$id" keep-two "${FM_TEST_CALL[@]}" \
    --title "Keep two" --reason "captain second choice pending" --repo sample >/dev/null \
    || fail "the shim second hold failed"
  show=$(tasks_in "$home" show "$hold" --full)
  assert_contains "$show" "hold_kind: captain" "the shim-created row is not a plain captain-held task"

  # A pre-collapse metadata attestation records SHORT keys; verify must resolve
  # them through the legacy composed identity.
  printf 'decisions_reviewed=1\ndecision_keys=keep-two,pick-one\n' >> "$home/state/$id.meta"
  run_captain "$home" verify "$id" >/dev/null \
    || fail "legacy short-key metadata did not verify against composed identities"

  # The shim's routed close records the routed work inside the captain decision
  # and clears the recorded edge.
  tasks_in "$home" add sample-legacy-work "Apply the legacy choice" \
    --kind ship --repo sample --blocked-by "$hold" >/dev/null
  tasks_in "$home" add sample-unrouted-work "Unrouted legacy work" \
    --kind ship --repo sample >/dev/null
  printf 'Use route north.\n' > "$home/route.txt"
  if run_shim "$home" resolve "$id" pick-one --decision-file "$home/route.txt" \
    --routed-to sample-missing-work > "$home/missing-route.out" 2> "$home/missing-route.err"; then
    fail "the shim resolve accepted a missing routed task"
  fi
  if run_shim "$home" resolve "$id" pick-one --decision-file "$home/route.txt" \
    --routed-to sample-unrouted-work > "$home/unrouted.out" 2> "$home/unrouted.err"; then
    fail "the shim resolve accepted work not blocked by the legacy decision"
  fi
  show=$(tasks_in "$home" show "$hold" --full)
  assert_contains "$show" "state: queued" "invalid shim routing closed the legacy decision"
  assert_not_contains "$show" "Resolution recorded" "invalid shim routing recorded an answer"
  run_shim "$home" resolve "$id" pick-one --decision-file "$home/route.txt" \
    --routed-to sample-legacy-work >/dev/null \
    || fail "the shim resolve path failed"
  show=$(tasks_in "$home" show "$hold" --full)
  assert_contains "$show" "state: done" "the shim resolve did not close the row"
  assert_contains "$show" "Use route north." "the shim resolve lost the captain decision"
  assert_contains "$show" "- sample-legacy-work" "the shim resolve lost the routed identities"
  show=$(tasks_in "$home" show sample-legacy-work --full)
  assert_contains "$show" "blocked: no" "the shim resolve did not release the routed work"

  old_hold=$(run_shim "$home" hold "$id" old-route "${FM_TEST_CALL[@]}" \
    --title "Old routed choice" --reason "captain old route pending" --repo sample)
  tasks_in "$home" add sample-old-routed-work "Apply the old routed choice" \
    --kind ship --repo sample --blocked-by "$old_hold" >/dev/null
  printf 'Use the historical route.\n' > "$home/old-route.txt"
  legacy_text=$(cat "$home/old-route.txt")
  if command -v shasum >/dev/null 2>&1; then
    legacy_digest=$(printf '%s' "$legacy_text" | shasum -a 256 | awk '{print $1}')
  else
    legacy_digest=$(printf '%s' "$legacy_text" | sha256sum | awk '{print $1}')
  fi
  printf 'Resolution recorded by fm-decision-hold.\nDecision digest: %s\nRouted identities: sample-old-routed-work\nResolution mode: routed\n\nCaptain decision:\n%s\n\nRouted work:\n- sample-old-routed-work\n' \
    "$legacy_digest" "$legacy_text" > "$home/old-route-body.txt"
  tasks_in "$home" update "$old_hold" --body-file "$home/old-route-body.txt" --archive-body >/dev/null
  run_shim "$home" resolve "$id" old-route --decision-file "$home/old-route.txt" \
    --routed-to sample-old-routed-work >/dev/null \
    || fail "the shim did not replay a matching pre-collapse routed record"
  show=$(tasks_in "$home" show "$old_hold" --full)
  assert_contains "$show" "state: done" "the replayed legacy resolve did not close its hold"
  show=$(tasks_in "$home" show sample-old-routed-work --full)
  assert_contains "$show" "blocked_by: none" "the replayed legacy resolve did not clear its recorded edge"

  # The shim decline path maps onto the same recorded answer.
  printf 'Declined: keep the current shape.\n' > "$home/decline.txt"
  run_shim "$home" decline "$id" keep-two --decision-file "$home/decline.txt" >/dev/null \
    || fail "the shim decline path failed"
  run_captain "$home" verify "$id" >/dev/null \
    || fail "shim-closed rows did not satisfy the completion gate"

  # A concrete-origin binding (a pre-collapse record) makes short channel keys
  # resolve through the composed identity.
  run_shim "$home" hold "$id" third-choice "${FM_TEST_CALL[@]}" \
    --title "Third choice" --reason "captain third choice pending" --repo sample >/dev/null
  run_shim "$home" bind legacy-src "$id" >/dev/null || fail "the shim bind path failed"
  [ "$(run_captain "$home" binding legacy-src)" = "$id" ] \
    || fail "the concrete-origin binding was not preserved"
  printf 'third-choice\toption b\t\n' \
    | run_captain "$home" answers "$(run_captain "$home" binding legacy-src)" \
        --source "legacy channel" >/dev/null \
    || fail "a short key did not resolve through the concrete-origin binding"
  show=$(tasks_in "$home" show "$id-decision-third-choice" --full)
  assert_contains "$show" "state: done" "the legacy-keyed answer did not close its row"

  run_shim "$home" hold "$id" fourth-choice "${FM_TEST_CALL[@]}" \
    --title "Fourth choice" --reason "captain fourth choice pending" --repo sample >/dev/null
  legacy_text=$(printf 'Captain answered this decision through legacy replay.\nDecision key: fourth-choice\nAnswer: option c\n')
  if command -v shasum >/dev/null 2>&1; then
    legacy_digest=$(printf '%s' "$legacy_text" | shasum -a 256 | awk '{print $1}')
  else
    legacy_digest=$(printf '%s' "$legacy_text" | sha256sum | awk '{print $1}')
  fi
  printf 'Resolution recorded by fm-decision-hold.\nDecision digest: %s\nRouted identities: none\nResolution mode: answered\n\nCaptain decision:\n%s\n' \
    "$legacy_digest" "$legacy_text" > "$home/legacy-body.txt"
  tasks_in "$home" update "$id-decision-fourth-choice" --body-file "$home/legacy-body.txt" --archive-body >/dev/null
  tasks_in "$home" "done" "$id-decision-fourth-choice" >/dev/null
  out=$(printf 'fourth-choice\toption c\t\n' \
    | run_captain "$home" answers "$id" --source "legacy replay") \
    || fail "an identical pre-collapse keyed answer was not idempotent"
  assert_contains "$out" "closed: $id-decision-fourth-choice" \
    "the pre-collapse keyed answer digest was treated as drift"
  out=$(printf '%s-decision-fourth-choice\toption c\t\n' "$id" \
    | run_captain "$home" answers --source "legacy replay") \
    || fail "a full legacy task-id replay without an origin was not idempotent"
  assert_contains "$out" "closed: $id-decision-fourth-choice" \
    "the origin-free legacy replay digest was treated as drift"
  pass "legacy identities, metadata, bindings, and the shim keep working"
}

# A board answer must reach the keyed-answer intake through the RUNNER, not just
# through a hand-fed `answers` call. The captain answered ten calls on a bearings
# board, the board accepted them, and nothing collected them: the source that
# collects a board is a supervised process, and while it was not running the
# board went on presenting as armed. Everything between the captured result and
# the closed task is asserted here end to end - capture, the wake that tells
# firstmate to look, and the recorded answer - because each of those was intact
# on its own while the chain as a whole delivered nothing.
test_board_answer_reaches_the_keyed_answer_intake() {
  local home sid stub out queue show
  home=$(make_home board-channel)
  sid=lavish-b0a4d0000000f1e2
  fm_test_track_procevent_home "$home" "$home/procevent-claims"

  run_captain "$home" hold sample-board-call "${FM_TEST_CALL[@]}" --title "Choose the sample board route" \
    --reason "captain board route choice pending" --repo sample >/dev/null \
    || fail "could not register the board call"

  # One published Lavish poll response carrying the captain's structured answer,
  # in the shape the adapter's own reader parses: a declared field order, an
  # indented CSV row, and the versioned answer context inside its prompt.
  stub="$home/board-source.sh"
  cat > "$stub" <<'SH'
#!/usr/bin/env bash
cat <<'OUT'
session:
  status: feedback
  session_ended: false
prompts[1]{tag,text,prompt}:
  "choice","Take the north route","Context data: {\"schema\":\"fm-bearings-answer.v1\",\"question\":\"sample-board-call\",\"selection\":\"north\",\"note\":\"\"}"
OUT
SH
  chmod +x "$stub"

  run_procevent "$home" register lavish "$sid" -- "$stub" >/dev/null \
    || fail "could not register the board source"
  run_captain "$home" bind "$sid" >/dev/null \
    || fail "could not bind the board source to the keyed-answer intake"

  out=$(run_procevent "$home" start "$sid" 2>&1) \
    || fail "the board source runner did not complete: $out"
  assert_contains "$out" "$sid.1.result" "the board answer was never durably captured: $out"
  assert_contains "$out" "answers-fed: $sid" \
    "the captured board answer never reached the keyed-answer intake: $out"

  queue=$(cat "$home/state/.wake-queue" 2>/dev/null || true)
  assert_contains "$queue" "check: procevent lavish $sid 1" \
    "the captured board answer produced no wake: $queue"

  show=$(tasks_in "$home" show sample-board-call --full)
  assert_contains "$show" "state: done" "the board answer did not close the captain call"
  assert_contains "$show" "north" "the board answer lost the captain's selection"
  assert_contains "$show" "the captured result $sid sequence 1" \
    "the recorded answer did not name the board result that carried it"
  pass "a board answer reaches the keyed-answer intake and wakes firstmate"
}

# The intake is channel-agnostic, so chat must reach it the same way a captured
# review does - for a task-id key, and for a legacy composed identity.
test_chat_channel_feeds_the_same_keyed_answer_intake() {
  local home id fb show list
  home=$(make_home chat-channel)
  id=sample-chat-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Review sample chat routing" --kind scout --repo sample --start >/dev/null \
    || fail "could not create the chat-channel origin"
  write_origin_meta "$home" "$id" ship
  printf 'needs-decision [key=chat-choice]: pick option A or option B\n' > "$home/state/$id.status"
  printf '# Chat review\n\nTwo captain choices remain.\n' > "$home/data/$id/report.md"
  run_shim "$home" hold "$id" chat-choice "${FM_TEST_CALL[@]}" \
    --title "Choose the sample chat option" --reason "captain chat choice pending" --repo sample >/dev/null \
    || fail "could not register the legacy chat row"
  run_captain "$home" hold sample-chat-followup "${FM_TEST_CALL[@]}" --title "Choose the chat follow-up" \
    --reason "captain follow-up choice pending" --repo sample >/dev/null \
    || fail "could not register the task-id chat call"
  run_captain "$home" hold sample-chat-reconcile "${FM_TEST_CALL[@]}" --title "Reconcile from chat" \
    --reason "captain chat reconcile pending" --repo sample >/dev/null \
    || fail "could not register the chat reconcile call"
  run_captain "$home" complete "$id" "$id-decision-chat-choice" sample-chat-followup \
    sample-chat-reconcile >/dev/null \
    || fail "completion failed for the chat calls"
  grep -F 'captain-held [key=chat-choice]' "$home/state/$id.status" >/dev/null \
    || fail "precondition: completion did not transfer the decision to its durable owner"

  fb="$home/fakebin"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  send-keys)
    shift
    literal=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    if [ "$literal" = 1 ]; then
      printf '%s' "${1:-}" >> "$FM_SEND_LOG"
    fi
    exit 0 ;;
  display-message)
    for a in "$@"; do case "$a" in *cursor_y*) printf '1\n'; exit 0 ;; esac; done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane) printf '╭────╮\n│    │\n╰────╯\n'; exit 0 ;;
  list-windows) exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"

  : > "$home/send.log"
  env PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$home" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_SEND_LOG="$home/send.log" FM_SEND_SETTLE=0 \
    "$ROOT/bin/fm-send.sh" "$id" --resolve-key chat-choice "go with option A" >/dev/null 2>&1 \
    || fail "an answer to a transferred legacy decision was refused by the chat channel"
  # The answer rides fm-send's durable inbox plane: the record carries the
  # text while the typed channel carries only the doorbell.
  grep -qF "go with option A" "$home/state/$id.inbox/001.msg" \
    || fail "the answer text never reached the worker's durable inbox record"
  show=$(tasks_in "$home" show "$id-decision-chat-choice" --full)
  assert_contains "$show" "state: done" "a chat answer left the legacy row open"
  assert_contains "$show" "Answer: go with option A" "the chat-answered row lost the captain answer"

  : > "$home/send.log"
  env PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$home" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_SEND_LOG="$home/send.log" FM_SEND_SETTLE=0 \
    "$ROOT/bin/fm-send.sh" "$id" --resolve-key sample-chat-followup "take the second option" >/dev/null 2>&1 \
    || fail "an answer keyed by a task id was refused by the chat channel"
  show=$(tasks_in "$home" show sample-chat-followup --full)
  assert_contains "$show" "state: done" "a chat answer left the task-id call open"
  assert_contains "$show" "Resolution mode: answered" "the chat-answered call did not record its close path"
  assert_contains "$show" "Answer: take the second option" "the chat-answered call lost the captain answer"
  assert_contains "$show" "answer sent to $id" "the chat-answered call lost its channel provenance"

  : > "$home/send.log"
  set +e
  env PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$home" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_SEND_LOG="$home/send.log" FM_SEND_SETTLE=0 \
    "$ROOT/bin/fm-send.sh" "$id" --resolve-key sample-chat-reconcile reconcile >/dev/null 2>&1
  set -e
  show=$(tasks_in "$home" show sample-chat-reconcile --full)
  assert_contains "$show" "state: queued" "a chat reconcile answer closed the call"
  list=$(run_captain "$home" reconcile list)
  assert_contains "$list" "reconcile-requests: 0" "a chat reconcile answer created a board request"
  printf 'Chat cannot authorize this closure.\n' > "$home/chat-reconcile.txt"
  if run_captain "$home" reconcile close sample-chat-reconcile \
    --evidence-file "$home/chat-reconcile.txt" >/dev/null 2>&1; then
    fail "a chat reconcile answer authorized evidence-backed closure"
  fi
  run_captain "$home" answer sample-chat-reconcile --decision-file "$home/chat-reconcile.txt" >/dev/null \
    || fail "could not close the chat reconcile fixture normally"

  if env PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$home" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_SEND_LOG="$home/send.log" FM_SEND_SETTLE=0 \
    "$ROOT/bin/fm-send.sh" "$id" --resolve-key sample-chat-followup "again" \
    > "$home/closed-key.out" 2> "$home/closed-key.err"; then
    fail "a key already closed in both ledgers was accepted"
  fi
  run_captain "$home" verify "$id" >/dev/null \
    || fail "chat-answered calls did not satisfy the completion gate"
  pass "the chat channel feeds the same keyed-answer intake a captured review does"
}

test_origin_slug_validation_precedes_path_construction() {
  local home
  home=$(make_home slug-validation)
  if run_captain "$home" complete "../escape" --none > "$home/escape.out" 2> "$home/escape.err"; then
    fail "complete accepted a path-escaping origin id"
  fi
  assert_grep "privacy-safe slug" "$home/escape.err" "the refusal must name the slug contract"
  if run_captain "$home" verify "../escape" > "$home/escape-verify.out" 2> "$home/escape-verify.err"; then
    fail "verify accepted a path-escaping origin id"
  fi
  if run_captain "$home" hold "bad id" "${FM_TEST_CALL[@]}" --title "x" --reason "y" > "$home/bad-hold.out" 2> "$home/bad-hold.err"; then
    fail "hold accepted an invalid task id"
  fi
  pass "completion and verification validate origins before constructing paths"
}

# --- record divergence ------------------------------------------------------

run_drain() {  # <home>
  local home=$1
  PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" FM_DIVERGENCE_TIMEOUT=120 \
    "$ROOT/bin/fm-wake-drain.sh" 2>/dev/null
}

# Reconstructs the 2026-08-06 loss with synthetic names: the answer was posted
# as a `resolved [key=...]` line and nothing else, so the status fold went quiet
# while the durable captain-held task stayed open and kept reading as if the
# captain had never spoken. Both identities that can carry a captain call must
# be caught - the collapsed one (the key IS the task id) and the legacy derived
# one a pre-collapse origin minted - and the report must reach the drain, which
# is where firstmate actually looks.
test_status_resolution_over_an_open_hold_is_signalled() {
  local home id out drain
  home=$(make_home divergence-signalled)
  id=sample-route-review
  tasks_in "$home" add "$id" "Investigate sample routing" --kind scout --repo sample --start >/dev/null \
    || fail "could not create the investigation fixture"
  write_origin_meta "$home" "$id"
  run_captain "$home" hold sample-route-call "${FM_TEST_CALL[@]}" \
    --title "Choose route: north or south" --reason "captain route choice pending" \
    --repo sample --origin "$id" >/dev/null \
    || fail "could not register the collapsed-identity captain call"
  run_captain "$home" hold "$id-decision-access" "${FM_TEST_CALL[@]}" \
    --title "Open or restricted sample access" --reason "captain access choice pending" \
    --repo sample --origin "$id" >/dev/null \
    || fail "could not register the legacy-identity captain call"
  cat > "$home/state/$id.status" <<'EOF'
working: report drafted
needs-decision [key=sample-route-call]: north or south
resolved [key=sample-route-call]: answered: north
needs-decision [key=access]: open or restricted sample access
resolved [key=access]: answered: restricted
done: report complete
EOF

  out=$(run_captain "$home" diverged) || fail "diverged failed on the reconstructed loss"
  printf '%s\n' "$out" | grep -F "sample-route-call	$id	sample-route-call" >/dev/null \
    || fail "the collapsed-identity divergence was not signalled: $out"
  printf '%s\n' "$out" | grep -F "$id-decision-access	$id	access" >/dev/null \
    || fail "the legacy-identity divergence was not signalled: $out"

  drain=$(run_drain "$home") || fail "the drain failed while reporting divergence"
  printf '%s\n' "$drain" | grep -F 'RECORD DIVERGENCE' >/dev/null \
    || fail "the divergence never reached the drain: $drain"
  printf '%s\n' "$drain" | grep -F 'sample-route-call [key=sample-route-call]' >/dev/null \
    || fail "the drain section omitted the collapsed-identity divergence: $drain"
  printf '%s\n' "$drain" | grep -F "$id-decision-access [key=access]" >/dev/null \
    || fail "the drain section omitted the legacy-identity divergence: $drain"

  # It signals; it never closes. Both records must survive the report unchanged,
  # because closing a captain call wrongly removes it from review entirely.
  assert_grep "sample-route-call" "$home/data/backlog.md" "the report must not remove the captain-held task"
  tasks_in "$home" show sample-route-call --full | grep -E '^  held: yes' >/dev/null \
    || fail "the report released or closed the captain-held task"
  [ "$(grep -c '^resolved \[key=sample-route-call\]' "$home/state/$id.status")" = 1 ] \
    || fail "the report rewrote the status log"

  # And it names BOTH reconciliation directions. A status resolution is not proof
  # the captain ruled: one of the real cases dissolved because its premise was
  # false and another was a question of fact whose first reading was wrong, so
  # the only safe instruction is "reconcile with what actually happened".
  printf '%s\n' "$drain" | grep -F 'fm-captain-hold.sh answer' >/dev/null \
    || fail "the drain section does not say how to record the captain's answer: $drain"
  printf '%s\n' "$drain" | grep -F 're-open the status decision' >/dev/null \
    || fail "the drain section does not offer the re-open direction: $drain"
  pass "a status resolution over a still-open captain-held task is signalled, not closed"
}

# The false-signal boundary, driven by the shapes that are genuinely fine. A
# captain call whose deliverable IS the decision has no routed work item at all,
# and that is legitimate: routed work must never be part of the test. Nor may a
# verified `captain-held` transfer, a still-open status decision, an already
# answered call, or an ordinary task that merely had a keyed question answered.
test_legitimate_holds_produce_no_divergence_signal() {
  local home id out drain answer
  home=$(make_home divergence-no-false-signal)
  id=sample-systems-review
  tasks_in "$home" add "$id" "Investigate sample systems" --kind scout --repo sample --start >/dev/null \
    || fail "could not create the investigation fixture"
  write_origin_meta "$home" "$id"

  # (1) The decision IS the deliverable: held for the captain, nothing routed,
  # no status line anywhere naming it.
  run_captain "$home" hold sample-standalone-call "${FM_TEST_CALL[@]}" \
    --title "Adopt the sample naming convention" --reason "captain call with no routed work" \
    --repo sample >/dev/null || fail "could not register the deliverable-is-the-decision call"
  # (2) The verified transfer: still open structurally, closed on the status side
  # by the captain-held verb command_complete writes.
  run_captain "$home" hold sample-transfer-call "${FM_TEST_CALL[@]}" \
    --title "Choose the sample retention window" --reason "captain retention choice pending" \
    --repo sample >/dev/null || fail "could not register the transferred call"
  # (4) An already answered call whose status line reads resolved.
  run_captain "$home" hold sample-answered-call "${FM_TEST_CALL[@]}" \
    --title "Choose the sample export format" --reason "captain export choice pending" \
    --repo sample >/dev/null || fail "could not register the answered call"
  answer="$home/answer.txt"
  printf 'Export as CSV.\n' > "$answer"
  run_captain "$home" answer sample-answered-call --decision-file "$answer" >/dev/null \
    || fail "could not record the captain answer fixture"
  # (5) An ordinary in-flight work item that is not held for the captain.
  tasks_in "$home" add sample-plain-work "Ordinary sample work" --kind ship --repo sample --start >/dev/null \
    || fail "could not create the ordinary work fixture"

  cat > "$home/state/$id.status" <<'EOF'
working: report drafted
needs-decision [key=sample-transfer-call]: choose the retention window
captain-held [key=sample-transfer-call]: tracked by sample-transfer-call
needs-decision [key=sample-open-call]: still open on both sides
needs-decision [key=sample-answered-call]: choose the export format
resolved [key=sample-answered-call]: answered: CSV
needs-decision [key=sample-plain-work]: worker question about the sample fixture
resolved [key=sample-plain-work]: answered: go ahead
EOF
  # (3) A still-open status decision whose structured twin is also still open.
  run_captain "$home" hold sample-open-call "${FM_TEST_CALL[@]}" \
    --title "Choose the sample refresh cadence" --reason "captain cadence choice pending" \
    --repo sample >/dev/null || fail "could not register the still-open call"

  out=$(run_captain "$home" diverged) || fail "diverged failed on the legitimate shapes"
  [ -z "$out" ] || fail "legitimate captain holds produced a false divergence signal: $out"

  drain=$(run_drain "$home") || fail "the drain failed on the legitimate shapes"
  if printf '%s\n' "$drain" | grep -F 'RECORD DIVERGENCE' >/dev/null; then
    fail "the drain printed a divergence section with nothing diverging: $drain"
  fi
  printf '%s\n' "$drain" | grep -F 'sample-open-call' >/dev/null \
    || fail "setup error: the still-open decision should still reach OPEN DECISIONS: $drain"
  pass "a captain call with no routed work, a verified transfer, an open decision, and an answered call all stay silent"
}

# The originating work item is itself the captain call, which is what the policy
# prefers ("hold the work item the question gates"). Cleanup of that finished
# work must never be the act that closes the captain's own row: the deliverable
# is recorded on the still-held row, the call keeps reading as open on the
# board, and only a recorded answer closes it. An ordinary finished task in the
# same home must still close exactly as before, and discard authority covers
# unlanded work, never the captain's question.
test_teardown_never_closes_a_captain_held_task() {
  local home id plain forced json show
  home=$(make_home teardown-held)
  id=sample-attach-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Investigate sample attachment evidence" --kind scout \
    --repo sample --start >/dev/null || fail "could not create the investigation fixture"
  write_origin_meta "$home" "$id"
  printf 'done: report complete\n' > "$home/state/$id.status"
  printf '# Sample attachment evidence\n\nThe captain must choose inline or by-reference attachments.\n' \
    > "$home/data/$id/report.md"
  run_captain "$home" hold "$id" "${FM_TEST_CALL[@]}" \
    --reason "captain must choose inline or by-reference attachments" >/dev/null \
    || fail "could not hold the originating work item for the captain"
  complete_through_sibling "$home" "$id" >/dev/null \
    || fail "completion gate failed with the origin as its own captain call"

  run_teardown "$home" "$id" > "$home/teardown.out" 2> "$home/teardown.err" \
    || fail "cleanup of a captain-held investigation failed: $(cat "$home/teardown.err")"
  show=$(tasks_in "$home" show "$id" --full) || fail "the captain-held row is gone after cleanup"
  assert_not_contains "$show" "state: done" \
    "cleanup closed the captain call with no recorded answer"
  assert_contains "$show" "state: queued" "the finished work's row still reads as worked on"
  assert_contains "$show" "held: yes" "cleanup lifted the captain hold"
  assert_contains "$show" "hold_kind: captain" "cleanup dropped the captain hold"
  assert_contains "$show" "Deliverable of the finished work: report data/$id/report.md" \
    "the deliverable was not recorded on the still-open row"
  assert_absent "$home/state/$id.meta" "cleanup did not release the finished worker record"
  assert_absent "$home/state/$id.backlog-close" \
    "successful cleanup left its pending transition record behind"
  assert_grep "still held for the captain" "$home/teardown.out" \
    "cleanup did not say the row stays open for the captain"
  json=$(run_bearings "$home") || fail "Bearings failed after cleanup of a captain-held task"
  printf '%s' "$json" | jq -e --arg id "$id" '
    (.decisions_open | any(.id == $id and .verb == "captain-hold"))
  ' >/dev/null || fail "the board no longer surfaces the captain call: $json"

  # The ordinary path is untouched: a finished task with no captain call closes.
  plain=sample-plain-review
  mkdir -p "$home/data/$plain"
  tasks_in "$home" add "$plain" "Investigate the sample cache" --kind scout \
    --repo sample --start >/dev/null || fail "could not create the ordinary fixture"
  write_origin_meta "$home" "$plain"
  printf 'done: report complete\n' > "$home/state/$plain.status"
  printf '# Sample cache\n\nNothing waits on the captain.\n' > "$home/data/$plain/report.md"
  run_captain "$home" complete "$plain" --none >/dev/null \
    || fail "completion gate failed for the ordinary investigation"
  run_teardown "$home" "$plain" > "$home/plain.out" 2> "$home/plain.err" \
    || fail "ordinary cleanup failed: $(cat "$home/plain.err")"
  show=$(tasks_in "$home" show "$plain" --full) || fail "the ordinary row vanished"
  assert_contains "$show" "state: done" "ordinary cleanup no longer closes its backlog item"
  assert_contains "$show" "data/$plain/report.md" "ordinary cleanup lost the report link"
  assert_absent "$home/state/$plain.backlog-close" "ordinary cleanup left its pending close behind"

  # Discard authority covers unlanded work, never the captain's question.
  forced=sample-forced-review
  mkdir -p "$home/data/$forced"
  tasks_in "$home" add "$forced" "Investigate the sample forced path" --kind scout \
    --repo sample --start >/dev/null || fail "could not create the forced fixture"
  write_origin_meta "$home" "$forced"
  printf 'done: report complete\n' > "$home/state/$forced.status"
  printf '# Sample forced path\n\nOne captain choice remains.\n' > "$home/data/$forced/report.md"
  run_captain "$home" hold "$forced" "${FM_TEST_CALL[@]}" --reason "captain must choose the sample forced path" >/dev/null \
    || fail "could not hold the forced fixture for the captain"
  PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$TEARDOWN" "$forced" --force \
    > "$home/forced.out" 2> "$home/forced.err" \
    || fail "forced cleanup failed: $(cat "$home/forced.err")"
  show=$(tasks_in "$home" show "$forced" --full) || fail "forced cleanup erased the captain-held row"
  assert_not_contains "$show" "state: done" \
    "discard authority closed a captain call with no recorded answer"
  assert_contains "$show" "state: queued" "forced cleanup left the captain call reading as worked on"
  assert_contains "$show" "hold_kind: captain" "forced cleanup dropped the captain hold"

  # Only a recorded answer closes the captain call, and the deliverable survives it.
  printf 'Ship attachments by reference.\n' > "$home/answer.txt"
  run_captain "$home" answer "$id" --decision-file "$home/answer.txt" >/dev/null \
    || fail "the surviving captain call could not be answered"
  show=$(tasks_in "$home" show "$id" --full) || fail "the answered row is gone"
  assert_contains "$show" "state: done" "the recorded answer did not close the captain call"
  assert_contains "$show" "Ship attachments by reference." "the captain's words were not recorded"
  assert_contains "$show" "Deliverable of the finished work: report data/$id/report.md" \
    "the answer lost the recorded deliverable"
  pass "cleanup leaves a captain-held work item open with its deliverable, and only an answer closes it"
}

test_retained_row_artifacts_survive_captain_answers() {
  local home retained_id precedence_id rejected_id rejected_local_id report_question_id
  local approved_id released_id local_id answered_id reportless_scout_id legacy_id
  local repo wt
  local local_repo local_wt
  local precedence_pr rejected_pr approved_pr released_pr json show
  home=$(make_home retained-row-artifacts)
  perl -0pi -e 's/done_keep = 10/done_keep = 20/' "$home/.tasks.toml"
  if [ "${FM_RETAINED_ARTIFACT_GROUP:-reports}" = reports ]; then
  retained_id=sample-retained-report
  mkdir -p "$home/data/$retained_id"
  tasks_in "$home" add "$retained_id" "Investigate retained report evidence" --kind scout \
    --repo sample --start >/dev/null || fail "could not create the retained report fixture"
  write_origin_meta "$home" "$retained_id"
  printf 'done: report complete\n' > "$home/state/$retained_id.status"
  printf '# Retained report\n\nThe captain must choose the follow-up.\n' \
    > "$home/data/$retained_id/report.md"
  run_captain "$home" hold "$retained_id" "${FM_TEST_CALL[@]}" --reason "captain must choose the report follow-up" \
    >/dev/null || fail "could not hold the retained report"
  complete_through_sibling "$home" "$retained_id" >/dev/null \
    || fail "completion gate failed for the retained report"
  run_teardown "$home" "$retained_id" > "$home/retained-teardown.out" \
    2> "$home/report-teardown.err" \
    || fail "retained report cleanup failed: $(cat "$home/report-teardown.err")"
  printf 'Proceed with the report follow-up.\n' > "$home/report-answer.txt"
  run_captain "$home" answer "$retained_id" --decision-file "$home/report-answer.txt" >/dev/null \
    || fail "could not answer the retained report call"

  precedence_id=sample-retained-report-pr-title
  precedence_pr=https://github.com/sample/sample/pull/21
  mkdir -p "$home/data/$precedence_id"
  tasks_in "$home" add "$precedence_id" "Investigate $precedence_pr regression" --kind scout \
    --repo sample --start >/dev/null || fail "could not create the report precedence fixture"
  write_origin_meta "$home" "$precedence_id"
  printf 'done: report complete\n' > "$home/state/$precedence_id.status"
  printf '# Retained report with pull request context\n' \
    > "$home/data/$precedence_id/report.md"
  run_captain "$home" hold "$precedence_id" "${FM_TEST_CALL[@]}" \
    --reason "captain must choose the report follow-up" >/dev/null \
    || fail "could not hold the report precedence fixture"
  complete_through_sibling "$home" "$precedence_id" >/dev/null \
    || fail "completion gate failed for the report precedence fixture"
  run_teardown "$home" "$precedence_id" > "$home/precedence-teardown.out" \
    2> "$home/precedence-teardown.err" \
    || fail "report precedence cleanup failed: $(cat "$home/precedence-teardown.err")"
  printf 'Proceed with the pull-request regression report.\n' \
    > "$home/precedence-answer.txt"
  run_captain "$home" answer "$precedence_id" \
    --decision-file "$home/precedence-answer.txt" >/dev/null \
    || fail "could not answer the report precedence call"
  show=$(tasks_in "$home" show "$precedence_id" --full) \
    || fail "the report precedence row disappeared"
  assert_contains "$show" "state: done" "the report precedence answer did not close its call"
  assert_contains "$show" "hold_kind: captain" \
    "the report precedence row lost its retained-scout evidence"

  elif [ "$FM_RETAINED_ARTIFACT_GROUP" = rejected ]; then
  rejected_id=sample-rejected-merge
  rejected_pr="https://github.com/sample/sample/pull/22"
  tasks_in "$home" add "$rejected_id" "Decide whether $rejected_pr may merge" --kind ship \
    --repo sample --start >/dev/null || fail "could not create the rejected merge fixture"
  run_captain "$home" hold "$rejected_id" "${FM_TEST_CALL[@]}" --reason "captain merge approval pending" \
    >/dev/null || fail "could not hold the rejected merge"
  printf 'Do not merge this pull request.\n' > "$home/rejected-answer.txt"
  run_captain "$home" answer "$rejected_id" --decision-file "$home/rejected-answer.txt" \
    >/dev/null || fail "could not record the rejected merge"
  show=$(tasks_in "$home" show "$rejected_id" --full) || fail "the rejected merge disappeared"
  assert_contains "$show" "state: done" "the rejected merge answer did not close its call"
  assert_contains "$show" "hold_kind: captain" "the rejected merge lost its non-release evidence"

  rejected_local_id=sample-rejected-local
  tasks_in "$home" add "$rejected_local_id" "Decide whether to land local main" --kind ship \
    --repo sample --start >/dev/null || fail "could not create the rejected local fixture"
  run_captain "$home" hold "$rejected_local_id" "${FM_TEST_CALL[@]}" --reason "captain local merge approval pending" \
    >/dev/null || fail "could not hold the rejected local merge"
  printf 'Do not land this change locally.\n' > "$home/rejected-local-answer.txt"
  run_captain "$home" answer "$rejected_local_id" \
    --decision-file "$home/rejected-local-answer.txt" >/dev/null \
    || fail "could not record the rejected local merge"
  show=$(tasks_in "$home" show "$rejected_local_id" --full) \
    || fail "the rejected local merge disappeared"
  assert_contains "$show" "state: done" "the rejected local answer did not close its call"
  assert_contains "$show" "hold_kind: captain" \
    "the rejected local merge lost its non-release evidence"

  report_question_id=sample-report-path-question
  tasks_in "$home" add "$report_question_id" \
    "Decide whether data/$report_question_id/report.md should be published" --kind ship \
    --repo sample --start >/dev/null || fail "could not create the report-path question fixture"
  run_captain "$home" hold "$report_question_id" "${FM_TEST_CALL[@]}" \
    --reason "captain report publication decision pending" >/dev/null \
    || fail "could not hold the report-path question"
  printf 'Do not publish this report.\n' > "$home/report-question-answer.txt"
  run_captain "$home" answer "$report_question_id" \
    --decision-file "$home/report-question-answer.txt" >/dev/null \
    || fail "could not record the report-path answer"
  show=$(tasks_in "$home" show "$report_question_id" --full) \
    || fail "the report-path question disappeared"
  assert_contains "$show" "state: done" "the report-path answer did not close its call"
  assert_contains "$show" "hold_kind: captain" \
    "the report-path question lost its non-release evidence"

  elif [ "$FM_RETAINED_ARTIFACT_GROUP" = approved ]; then
  approved_id=sample-approved-merge
  approved_pr="https://github.com/sample/sample/pull/23"
  repo="$home/projects/sample-approved"
  wt="$home/projects/$approved_id"
  fm_git_worktree "$repo" "$wt" fm/approved-merge
  tasks_in "$home" add "$approved_id" "Ship the approved pull request $approved_pr" --kind ship \
    --repo sample --start >/dev/null || fail "could not create the approved merge fixture"
  fm_write_meta "$home/state/$approved_id.meta" \
    "window=firstmate:fm-$approved_id" "endpoint_task_id=$approved_id" "worktree=$wt" \
    "project=$repo" "harness=codex" "kind=ship" "mode=no-mistakes" \
    "pr=$approved_pr" "spawn_gen=fixture-$approved_id"
  printf 'done: PR %s merged\n' "$approved_pr" > "$home/state/$approved_id.status"
  run_captain "$home" hold "$approved_id" "${FM_TEST_CALL[@]}" --reason "captain merge approval pending" \
    >/dev/null || fail "could not hold the approved merge"
  printf 'Merge the approved pull request.\n' > "$home/approved-answer.txt"
  run_captain "$home" answer "$approved_id" --release \
    --decision-file "$home/approved-answer.txt" >/dev/null \
    || fail "could not release the approved merge"
  show=$(tasks_in "$home" show "$approved_id" --full) || fail "the approved merge disappeared"
  assert_not_contains "$show" "hold_kind: captain" "merge approval retained its captain hold kind"
  run_teardown "$home" "$approved_id" > "$home/approved-teardown.out" \
    2> "$home/approved-teardown.err" \
    || fail "approved merge cleanup failed: $(cat "$home/approved-teardown.err")"

  local_id=sample-released-local
  local_repo="$home/projects/sample-local"
  local_wt="$home/projects/$local_id"
  fm_git_worktree "$local_repo" "$local_wt" "fm/$local_id"
  printf 'landed locally\n' > "$local_wt/local.txt"
  git -C "$local_wt" add local.txt
  git -C "$local_wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' \
    commit -qm 'local delivery'
  tasks_in "$home" add "$local_id" "Land the approved local-only change" --kind ship \
    --repo sample --start >/dev/null || fail "could not create the released local fixture"
  fm_write_meta "$home/state/$local_id.meta" \
    "window=firstmate:fm-$local_id" "endpoint_task_id=$local_id" "worktree=$local_wt" \
    "project=$local_repo" "harness=codex" "kind=ship" "mode=local-only" \
    "spawn_gen=fixture-$local_id"
  printf 'done: local merge ready\n' > "$home/state/$local_id.status"
  run_captain "$home" hold "$local_id" "${FM_TEST_CALL[@]}" --reason "captain local merge approval pending" \
    >/dev/null || fail "could not hold the released local merge"
  printf 'Land the approved change locally.\n' > "$home/local-answer.txt"
  run_captain "$home" answer "$local_id" --release \
    --decision-file "$home/local-answer.txt" >/dev/null \
    || fail "could not release the local merge"
  show=$(tasks_in "$home" show "$local_id" --full) || fail "the released local merge disappeared"
  assert_not_contains "$show" "hold_kind: captain" \
    "local merge approval retained its captain hold kind"
  PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-merge-local.sh" "$local_id" \
    > "$home/local-merge.out" 2> "$home/local-merge.err" \
    || fail "approved local merge failed: $(cat "$home/local-merge.err")"
  run_teardown "$home" "$local_id" > "$home/local-teardown.out" \
    2> "$home/local-teardown.err" \
    || fail "released local cleanup failed: $(cat "$home/local-teardown.err")"

  else
  released_id=sample-released-report
  released_pr=https://github.com/sample/sample/pull/24
  mkdir -p "$home/data/$released_id"
  tasks_in "$home" add "$released_id" "Investigate $released_pr report evidence" \
    --kind scout --repo sample --start >/dev/null \
    || fail "could not create the released report fixture"
  write_origin_meta "$home" "$released_id"
  printf 'done: report complete\n' > "$home/state/$released_id.status"
  printf '# Released report\n' > "$home/data/$released_id/report.md"
  run_captain "$home" hold "$released_id" "${FM_TEST_CALL[@]}" --reason "captain report release pending" \
    >/dev/null || fail "could not hold the released report"
  complete_through_sibling "$home" "$released_id" >/dev/null \
    || fail "completion gate failed for the released report"
  printf 'Release the completed report.\n' > "$home/released-answer.txt"
  run_captain "$home" answer "$released_id" --release \
    --decision-file "$home/released-answer.txt" >/dev/null \
    || fail "could not release the completed report"
  run_teardown "$home" "$released_id" > "$home/released-teardown.out" \
    2> "$home/released-teardown.err" \
    || fail "released report cleanup failed: $(cat "$home/released-teardown.err")"

  answered_id=sample-artifactless-captain-answer
  tasks_in "$home" add "$answered_id" "Choose the artifactless route" --kind captain \
    --repo sample --start >/dev/null || fail "could not create the artifactless captain call"
  run_captain "$home" hold "$answered_id" "${FM_TEST_CALL[@]}" --reason "captain route choice pending" \
    >/dev/null || fail "could not hold the artifactless captain call"
  printf 'Continue without a delivery artifact.\n' > "$home/artifactless-answer.txt"
  run_captain "$home" answer "$answered_id" --release \
    --decision-file "$home/artifactless-answer.txt" >/dev/null \
    || fail "could not release the artifactless captain call"
  tasks_in "$home" 'done' "$answered_id" >/dev/null \
    || fail "could not complete the released artifactless captain call"

  decision_local_id=sample-released-local-worded-decision
  tasks_in "$home" add "$decision_local_id" "Land the reviewed change" --kind ship \
    --repo sample --start >/dev/null \
    || fail "could not create the local-worded decision fixture"
  run_captain "$home" hold "$decision_local_id" "${FM_TEST_CALL[@]}" --reason "captain landing route pending" \
    >/dev/null || fail "could not hold the local-worded decision fixture"
  printf 'local main\n' > "$home/local-worded-answer.txt"
  run_captain "$home" answer "$decision_local_id" --release \
    --decision-file "$home/local-worded-answer.txt" >/dev/null \
    || fail "could not release the local-worded decision fixture"
  tasks_in "$home" 'done' "$decision_local_id" >/dev/null \
    || fail "could not complete the local-worded decision fixture"

  reportless_scout_id=sample-reportless-scout
  tasks_in "$home" add "$reportless_scout_id" "Investigate without a report" --kind scout \
    --repo sample --start >/dev/null || fail "could not create the reportless scout"
  tasks_in "$home" 'done' "$reportless_scout_id" >/dev/null \
    || fail "could not complete the reportless scout"

  legacy_id=sample-kindless-legacy-delivery
  tasks_in "$home" add "$legacy_id" "Complete the legacy work" --repo sample --start \
    >/dev/null || fail "could not create the kindless legacy delivery"
  tasks_in "$home" 'done' "$legacy_id" >/dev/null \
    || fail "could not complete the kindless legacy delivery"

  fi
  json=$(run_bearings "$home" --all-landed) \
    || fail "Bearings failed after retained delivery answers"
  case "${FM_RETAINED_ARTIFACT_GROUP:-reports}" in
    reports)
      printf '%s' "$json" | jq -e --arg id "$retained_id" --arg artifact "data/$retained_id/report.md" \
        --arg precedence_id "$precedence_id" --arg precedence "data/$precedence_id/report.md" \
        '(.landed | any(.id == $id and .artifact == $artifact)) and (.landed | any(.id == $precedence_id and .artifact == $precedence))' >/dev/null ;;
    rejected)
      printf '%s' "$json" | jq -e --arg id "$rejected_id" --arg local_id "$rejected_local_id" \
        --arg question_id "$report_question_id" \
        '(.landed | any(.id == $id) | not) and (.landed | any(.id == $local_id) | not) and (.landed | any(.id == $question_id) | not)' >/dev/null ;;
    approved)
      printf '%s' "$json" | jq -e --arg id "$approved_id" --arg artifact "$approved_pr" --arg local_id "$local_id" \
        '(.landed | any(.id == $id and .artifact == $artifact)) and (.landed | any(.id == $local_id))' >/dev/null ;;
    released)
      printf '%s' "$json" | jq -e --arg id "$released_id" --arg artifact "data/$released_id/report.md" \
        --arg answered_id "$answered_id" --arg scout_id "$reportless_scout_id" --arg legacy_id "$legacy_id" \
        --arg decision_id "$decision_local_id" \
        '(.landed | any(.id == $id and .artifact == $artifact)) and (.landed | any(.id == $answered_id) | not) and (.landed | any(.id == $scout_id) | not) and (.landed | any(.id == $legacy_id)) and (.landed | any(.id == $decision_id and .artifact == "-"))' >/dev/null ;;
  esac || fail "released, retained, or rejected deliveries were misclassified: $json"
  pass "release and scout report retention distinguish deliveries from rejected merge answers"
}

# Retention happens after destructive cleanup, through the same pending record
# an ordinary close stages first. A cleanup that fails part-way therefore leaves
# the row exactly as it was, and the next session start finishes the retention
# instead of closing the captain's question.
test_interrupted_cleanup_keeps_the_captain_call_recoverable() {
  local home id wt show rc bootstrap
  home=$(make_home teardown-held-interrupted)
  id=sample-held-cleanup-failure
  wt="$home/projects/$id"
  mkdir -p "$home/data/$id" "$wt" "$home/projects/sample"
  fm_git_worktree "$home/projects/sample" "$wt" "fm/$id"
  tasks_in "$home" add "$id" "Investigate failed sample cleanup" --kind scout \
    --repo sample --start >/dev/null || fail "could not create the cleanup-failure fixture"
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" "worktree=$wt" "project=$home/projects/sample" \
    "harness=codex" "kind=scout" "mode=scout" "spawn_gen=fixture-$id"
  printf 'done: report complete\n' > "$home/state/$id.status"
  printf '# Failed cleanup\n\nThe captain call remains open.\n' > "$home/data/$id/report.md"
  run_captain "$home" hold "$id" "${FM_TEST_CALL[@]}" --reason "captain must choose after cleanup retry" >/dev/null \
    || fail "could not hold the cleanup-failure fixture"
  complete_through_sibling "$home" "$id" >/dev/null \
    || fail "completion gate failed for the cleanup-failure fixture"
  cat > "$home/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$home/fakebin/treehouse"

  set +e
  PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$TEARDOWN" "$id" --force \
    > "$home/teardown.out" 2> "$home/teardown.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "cleanup succeeded despite the failed worktree return"
  assert_present "$home/state/$id.meta" "a failed cleanup removed the task record"
  assert_present "$home/state/$id.backlog-close" \
    "a failed cleanup lost the pending record that replays the retention"
  show=$(tasks_in "$home" show "$id" --full) || fail "a failed cleanup erased the captain call"
  assert_contains "$show" "state: in_flight" "a failed cleanup changed the row before cleanup succeeded"
  assert_contains "$show" "hold_kind: captain" "a failed cleanup dropped the captain hold"
  assert_not_contains "$show" "Deliverable of the finished work" \
    "the deliverable was recorded before destructive cleanup succeeded"

  fm_fake_exit0 "$home/fakebin" treehouse
  bootstrap=$(PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" FM_BOOTSTRAP_NETWORK=skip \
    "$ROOT/bin/fm-bootstrap.sh" 2>&1) \
    || fail "session start could not replay the interrupted retention: $bootstrap"
  assert_contains "$bootstrap" "kept the captain call for $id open" \
    "session start did not report the retained captain call"
  assert_absent "$home/state/$id.meta" "session start left the interrupted task record behind"
  assert_absent "$home/state/$id.backlog-close" "session start left the pending record behind"
  show=$(tasks_in "$home" show "$id" --full) || fail "session start erased the captain call"
  assert_not_contains "$show" "state: done" "session start closed the captain call with no recorded answer"
  assert_contains "$show" "state: queued" "session start did not return the captain call to the queue"
  assert_contains "$show" "hold_kind: captain" "session start dropped the captain hold"
  assert_contains "$show" "Deliverable of the finished work: report data/$id/report.md" \
    "session start did not record the finished work's deliverable"
  pass "an interrupted cleanup keeps the captain call recoverable and session start retains it"
}

test_answer_before_cleanup_replay_preserves_the_retained_report() {
  local home id wt rc bootstrap json
  home=$(make_home answer-before-cleanup-replay)
  id=sample-answer-before-cleanup-replay
  wt="$home/projects/$id"
  mkdir -p "$home/data/$id" "$wt" "$home/projects/sample"
  fm_git_worktree "$home/projects/sample" "$wt" "fm/$id"
  tasks_in "$home" add "$id" "Investigate answer before cleanup replay" --kind scout \
    --repo sample --start >/dev/null || fail "could not create the answer-before-replay fixture"
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" "worktree=$wt" "project=$home/projects/sample" \
    "harness=codex" "kind=scout" "mode=scout" "spawn_gen=fixture-$id"
  printf 'done: report complete\n' > "$home/state/$id.status"
  printf '# Interrupted cleanup\n\nThe captain call remains open.\n' > "$home/data/$id/report.md"
  run_captain "$home" hold "$id" "${FM_TEST_CALL[@]}" --reason "captain must choose after interrupted cleanup" \
    >/dev/null || fail "could not hold the answer-before-replay fixture"
  complete_through_sibling "$home" "$id" >/dev/null \
    || fail "completion gate failed for the answer-before-replay fixture"
  cat > "$home/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$home/fakebin/treehouse"

  set +e
  PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$TEARDOWN" "$id" --force \
    > "$home/teardown.out" 2> "$home/teardown.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "cleanup succeeded despite the failed worktree return"
  assert_present "$home/state/$id.backlog-close" \
    "the interrupted cleanup lost its retained-artifact record"

  printf 'Proceed with the reported result.\n' > "$home/answer.txt"
  run_captain "$home" answer "$id" --decision-file "$home/answer.txt" >/dev/null \
    || fail "the captain could not answer before cleanup replay"
  fm_fake_exit0 "$home/fakebin" treehouse
  bootstrap=$(PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" FM_BOOTSTRAP_NETWORK=skip \
    "$ROOT/bin/fm-bootstrap.sh" 2>&1) \
    || fail "session start could not replay cleanup after the answer: $bootstrap"
  assert_absent "$home/state/$id.meta" "session start left the interrupted task record behind"
  assert_absent "$home/state/$id.backlog-close" "session start left the pending record behind"
  json=$(run_bearings "$home") || fail "Bearings failed after the answer-before-replay lifecycle"
  printf '%s' "$json" | jq -e \
    --arg id "$id" --arg report "data/$id/report.md" \
    '.landed | any(.id == $id and .artifact == $report)' >/dev/null \
    || fail "the retained report disappeared when the captain answered before replay: $json"
  pass "an answer before cleanup replay preserves the retained report"
}

test_answer_before_cleanup_replay_notes_a_retained_gerrit_change() {
  local home id repo wt rc show real_tasks_axi gerrit_url=https://gerrit.example.com/c/project/+/12345
  home=$(make_home answer-before-replay-gerrit)
  id=sample-answer-before-replay-gerrit
  repo="$home/projects/sample"
  wt="$home/projects/$id"
  fm_git_worktree "$repo" "$wt" fm/answer-before-replay-gerrit
  tasks_in "$home" add "$id" "Ship the held Gerrit change" --kind ship \
    --repo sample --start >/dev/null || fail "could not create the held Gerrit answer fixture"
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" "worktree=$wt" \
    "project=$repo" "harness=codex" "kind=ship" "mode=no-mistakes" \
    "pr=$gerrit_url" "spawn_gen=fixture-$id"
  printf 'done: change landed\n' > "$home/state/$id.status"
  run_captain "$home" hold "$id" "${FM_TEST_CALL[@]}" --reason "captain must choose the follow-up" >/dev/null \
    || fail "could not hold the landed Gerrit task for the captain"
  real_tasks_axi=$(command -v tasks-axi)
  cat > "$home/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
previous=
for arg in "\$@"; do
  if [ "\$previous" = --pr ] && ! [[ "\$arg" =~ ^https://github\.com/[^/]+/[^/]+/pull/[0-9]+\$ ]]; then
    echo "error: \"Task pr link must be a canonical pull request URL\""
    exit 1
  fi
  previous=\$arg
done
exec "$real_tasks_axi" "\$@"
SH
  chmod +x "$home/fakebin/tasks-axi"
  cat > "$home/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$home/fakebin/treehouse"

  set +e
  PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$TEARDOWN" "$id" --force \
    > "$home/teardown.out" 2> "$home/teardown.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "cleanup succeeded despite the failed worktree return"
  assert_present "$home/state/$id.backlog-close" \
    "the interrupted cleanup lost its retained-artifact record"

  printf 'Proceed with the landed change.\n' > "$home/answer.txt"
  run_captain "$home" answer "$id" --decision-file "$home/answer.txt" >/dev/null \
    || fail "the captain could not answer a Gerrit task before cleanup replay"
  show=$(tasks_in "$home" show "$id" --full) || fail "the answered Gerrit row is gone"
  assert_contains "$show" "state: done" "the answer did not close the Gerrit row"
  assert_contains "$show" "Gerrit change $gerrit_url" \
    "the answer dropped the retained Gerrit change URL"
  pass "an answer before cleanup replay notes the retained Gerrit change"
}

test_unusable_pending_close_record_names_its_reason() {
  local home id wt rc err marker
  home=$(make_home unusable-pending-close-reason)
  id=sample-unusable-pending-close
  wt="$home/projects/$id"
  marker="$home/state/$id.backlog-close"
  mkdir -p "$home/data/$id" "$wt" "$home/projects/sample" "$home/elsewhere"
  fm_git_worktree "$home/projects/sample" "$wt" "fm/$id"
  tasks_in "$home" add "$id" "Investigate the unusable pending close" --kind scout \
    --repo sample --start >/dev/null || fail "could not create the unusable pending-close fixture"
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" "worktree=$wt" "project=$home/projects/sample" \
    "harness=codex" "kind=scout" "mode=scout" "spawn_gen=fixture-$id"
  printf 'done: report complete\n' > "$home/state/$id.status"
  printf '# Unusable pending close\n\nThe captain call remains open.\n' > "$home/data/$id/report.md"
  run_captain "$home" hold "$id" "${FM_TEST_CALL[@]}" --reason "captain must choose after interrupted cleanup" \
    >/dev/null || fail "could not hold the unusable pending-close fixture"
  complete_through_sibling "$home" "$id" >/dev/null \
    || fail "completion gate failed for the unusable pending-close fixture"
  cat > "$home/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$home/fakebin/treehouse"

  set +e
  PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$TEARDOWN" "$id" --force \
    > "$home/teardown.out" 2> "$home/teardown.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "cleanup succeeded despite the failed worktree return"
  assert_present "$marker" "the interrupted cleanup lost its retained-artifact record"
  sed "s|^data=.*$|data=$home/elsewhere|" "$marker" > "$marker.rewritten" \
    || fail "could not rewrite the pending-close record"
  mv "$marker.rewritten" "$marker"

  printf 'Proceed with the reported result.\n' > "$home/answer.txt"
  set +e
  err=$(run_captain "$home" answer "$id" --decision-file "$home/answer.txt" 2>&1 >/dev/null)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "the unusable pending-close record was answered as if it were valid"
  assert_contains "$err" "$marker" \
    "the refusal did not name the pending-close record the captain must repair"
  assert_contains "$err" "foreign data directory" \
    "the refusal did not name why the pending-close record could not be used"
  pass "an unusable pending-close record names its reason instead of a bare refusal"
}

test_relocated_report_does_not_wedge_an_answer_before_replay() {
  local home data id wt rc show bootstrap json
  home=$(make_home relocated-answer-before-replay)
  data="$home/données"
  mv "$home/data" "$data"
  id=sample-relocated-answer-before-replay
  wt="$home/projects/$id"
  mkdir -p "$home/data" "$data/$id" "$wt" "$home/projects/sample"
  fm_git_worktree "$home/projects/sample" "$wt" "fm/$id"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
  (cd "$home" && tasks-axi add "$id" "Investigate relocated answer replay" --kind scout \
    --repo sample --start --file "$data/backlog.md" >/dev/null) \
    || fail "could not create the relocated answer-before-replay fixture"
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" "worktree=$wt" "project=$home/projects/sample" \
    "harness=codex" "kind=scout" "mode=scout" "spawn_gen=fixture-$id"
  printf 'done: report complete\n' > "$home/state/$id.status"
  printf '# Relocated interrupted cleanup\n\nThe captain call remains open.\n' > "$data/$id/report.md"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-captain-hold.sh" hold "$id" "${FM_TEST_CALL[@]}" \
    --reason "captain must choose after relocated interrupted cleanup" >/dev/null \
    || fail "could not hold the relocated answer-before-replay fixture"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-captain-hold.sh" hold "$id-call" "${FM_TEST_CALL[@]}" --title "Sibling captain call" \
    --reason "captain must decide the sibling call" --repo sample --origin "$id" >/dev/null \
    || fail "could not hold the sibling captain call"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-captain-hold.sh" complete "$id" "$id-call" >/dev/null \
    || fail "completion gate failed for the relocated answer-before-replay fixture"
  cat > "$home/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$home/fakebin/treehouse"

  set +e
  PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$data" \
    FM_CONFIG_OVERRIDE="$home/config" "$TEARDOWN" "$id" --force \
    > "$home/teardown.out" 2> "$home/teardown.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "relocated cleanup succeeded despite the failed worktree return"
  assert_present "$home/state/$id.backlog-close" \
    "the interrupted relocated cleanup lost its pending record"

  printf 'Proceed despite the reporting limitation.\n' > "$home/answer.txt"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-captain-hold.sh" answer "$id" --decision-file "$home/answer.txt" \
    >/dev/null || fail "the unsupported relocated report wedged the captain's answer"
  show=$(cd "$home" && tasks-axi show "$id" --full --file "$data/backlog.md") \
    || fail "the answered relocated row disappeared"
  assert_contains "$show" "state: done" "the relocated report kept the answered call open"
  assert_contains "$show" "held: no" "the relocated report kept the answered call held"

  fm_fake_exit0 "$home/fakebin" treehouse
  bootstrap=$(PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$data" \
    FM_CONFIG_OVERRIDE="$home/config" FM_BOOTSTRAP_NETWORK=skip \
    "$ROOT/bin/fm-bootstrap.sh" 2>&1) \
    || fail "session start could not replay relocated cleanup after the answer: $bootstrap"
  assert_absent "$home/state/$id.meta" "session start left the relocated task record behind"
  assert_absent "$home/state/$id.backlog-close" "session start left the relocated pending record behind"
  json=$(PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_DATA_OVERRIDE="$data" \
    FM_BEARINGS_NOW=2026-07-14T12:00:00Z "$BEARINGS" --json) \
    || fail "Bearings failed after the relocated answer-before-replay lifecycle"
  printf '%s' "$json" | jq -e --arg id "$id" \
    '.landed | any(.id == $id) | not' >/dev/null \
    || fail "the unsupported relocated report was published as a landed delivery: $json"
  pass "an unsupported relocated report does not wedge the captain's answer"
}

# A home whose data directory is relocated keeps one backlog; the predicate and
# the retention must address it the way teardown does, not FM_HOME/data.
test_teardown_retains_captain_calls_in_a_relocated_backlog() {
  local home data id show
  home=$(make_home teardown-relocated-hold)
  data="$home/records"
  mv "$home/data" "$data"
  id=sample-relocated-hold
  mkdir -p "$home/data" "$data/$id"
  # A backlog at the default location stays empty, so a wrongly addressed read
  # would find no row at all.
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
  (cd "$home" && tasks-axi add "$id" "Investigate relocated sample hold" --kind scout \
    --repo sample --start --file "$data/backlog.md" >/dev/null) \
    || fail "could not create the relocated captain-hold fixture"
  write_origin_meta "$home" "$id" scout "$data"
  printf 'done: report complete\n' > "$home/state/$id.status"
  printf '# Relocated hold\n\nThe captain call remains open.\n' > "$data/$id/report.md"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-captain-hold.sh" hold "$id" "${FM_TEST_CALL[@]}" \
    --reason "captain must choose the relocated sample outcome" >/dev/null \
    || fail "could not hold the relocated work item"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-captain-hold.sh" hold "$id-call" "${FM_TEST_CALL[@]}" --title "Sibling captain call" \
    --reason "captain must decide the sibling call" --repo sample --origin "$id" >/dev/null \
    || fail "could not hold the sibling captain call"
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-captain-hold.sh" complete "$id" "$id-call" >/dev/null \
    || fail "completion gate failed for the relocated captain hold"

  PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$data" \
    FM_CONFIG_OVERRIDE="$home/config" "$TEARDOWN" "$id" \
    > "$home/teardown.out" 2> "$home/teardown.err" \
    || fail "cleanup of the relocated captain hold failed: $(cat "$home/teardown.err")"
  show=$(cd "$home" && tasks-axi show "$id" --full --file "$data/backlog.md") \
    || fail "the relocated captain-held row disappeared"
  assert_not_contains "$show" "state: done" "cleanup closed the relocated captain call"
  assert_contains "$show" "state: queued" "cleanup left the relocated captain call reading as worked on"
  assert_contains "$show" "hold_kind: captain" "cleanup dropped the relocated captain hold"
  assert_contains "$show" "Deliverable of the finished work: report records/$id/report.md" \
    "cleanup did not record the deliverable in the relocated backlog"
  assert_absent "$home/state/$id.meta" "cleanup left the relocated task record behind"
  assert_absent "$home/state/$id.backlog-close" "cleanup left its pending record behind"
  assert_no_grep "$id" "$home/data/backlog.md" "cleanup wrote to the empty default-location backlog"
  pass "cleanup retains captain calls in the configured backlog"
}

test_teardown_retains_a_gerrit_captain_call_with_its_change_url() {
  local home id repo wt show real_tasks_axi gerrit_url=https://gerrit.example.com/c/project/+/12345
  home=$(make_home teardown-held-gerrit)
  id=sample-held-gerrit
  repo="$home/projects/sample"
  wt="$home/projects/$id"
  fm_git_worktree "$repo" "$wt" fm/held-gerrit
  tasks_in "$home" add "$id" "Ship the held Gerrit change" --kind ship \
    --repo sample --start >/dev/null || fail "could not create the held Gerrit fixture"
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" "worktree=$wt" \
    "project=$repo" "harness=codex" "kind=ship" "mode=no-mistakes" \
    "pr=$gerrit_url" "spawn_gen=fixture-$id"
  printf 'done: change landed\n' > "$home/state/$id.status"
  run_captain "$home" hold "$id" "${FM_TEST_CALL[@]}" --reason "captain must choose the follow-up" >/dev/null \
    || fail "could not hold the landed Gerrit task for the captain"
  # Pin the refusal tasks-axi applies to a --pr link that is not a canonical
  # GitHub pull request, so this case keeps reproducing whatever the installed
  # release accepts.
  real_tasks_axi=$(command -v tasks-axi)
  cat > "$home/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
previous=
for arg in "\$@"; do
  if [ "\$previous" = --pr ] && ! [[ "\$arg" =~ ^https://github\.com/[^/]+/[^/]+/pull/[0-9]+\$ ]]; then
    echo "error: \"Task pr link must be a canonical pull request URL\""
    exit 1
  fi
  previous=\$arg
done
exec "$real_tasks_axi" "\$@"
SH
  chmod +x "$home/fakebin/tasks-axi"

  run_teardown "$home" "$id" > "$home/teardown.out" 2> "$home/teardown.err" \
    || fail "cleanup of a captain-held Gerrit task failed: $(cat "$home/teardown.err")"
  show=$(tasks_in "$home" show "$id" --full) || fail "the captain-held Gerrit row is gone after cleanup"
  assert_contains "$show" "state: queued" "the held Gerrit row still reads as worked on"
  assert_contains "$show" "hold_kind: captain" "cleanup dropped the captain hold"
  assert_contains "$show" "Deliverable of the finished work: Gerrit change $gerrit_url" \
    "the Gerrit change URL was not recorded on the still-open row"
  assert_absent "$home/state/$id.backlog-close" \
    "successful cleanup left its pending transition record behind"
  pass "cleanup keeps a captain-held Gerrit task open and records its change URL"
}

test_merge_approval_releases_before_zero_done_retention() {
  local home id archive repo wt pr show
  home=$(make_home zero-done-retention)
  id=sample-zero-retention-merge
  archive="$home/data/done-archive.md"
  repo="$home/projects/sample"
  wt="$home/projects/$id"
  pr="https://github.com/sample/sample/pull/19"
  printf '%s\n' 'backend = "markdown"' '' '[markdown]' \
    'path = "data/backlog.md"' 'archive = "data/done-archive.md"' \
    'done_keep = 0' > "$home/.tasks.toml"
  fm_git_worktree "$repo" "$wt" fm/zero-retention-merge
  tasks_in "$home" add "$id" "Ship zero-retention merge $pr" --kind ship \
    --repo sample --start >/dev/null || fail "could not create the zero-retention fixture"
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" "worktree=$wt" \
    "project=$repo" "harness=codex" "kind=ship" "mode=no-mistakes" \
    "pr=$pr" "spawn_gen=fixture-$id"
  printf 'done: merge ready\n' > "$home/state/$id.status"
  run_captain "$home" hold "$id" "${FM_TEST_CALL[@]}" --reason "captain merge approval pending" >/dev/null \
    || fail "could not hold the zero-retention merge"
  printf 'Merge the approved change.\n' > "$home/merge-answer.txt"
  run_captain "$home" answer "$id" --release \
    --decision-file "$home/merge-answer.txt" >/dev/null \
    || fail "could not release the approved zero-retention merge"
  show=$(tasks_in "$home" show "$id" --full) || fail "the released merge row disappeared"
  assert_contains "$show" "state: in_flight" \
    "merge approval completed the zero-retention row before landing"
  assert_contains "$show" "Resolution mode: released" \
    "merge approval did not record the existing release mode"
  run_teardown "$home" "$id" > "$home/teardown.out" 2> "$home/teardown.err" \
    || fail "zero-retention cleanup failed: $(cat "$home/teardown.err")"
  assert_no_grep "$id" "$home/data/backlog.md" \
    "zero-retention cleanup kept the completed row in the active backlog"
  assert_grep "$id" "$archive" "zero-retention cleanup did not archive the completed row"
  assert_grep "$pr" "$archive" "zero-retention archival lost the merged pull request"
  assert_grep "Merge the approved change." "$archive" \
    "zero-retention archival lost the recorded merge approval"
  assert_absent "$home/state/$id.meta" "zero-retention cleanup retained task metadata"
  assert_absent "$home/state/$id.backlog-close" \
    "zero-retention cleanup retained its pending close record"
  pass "merge approval releases before zero-retention cleanup records completion"
}

test_pr_merge_entrypoint_refuses_a_captain_held_task() {
  local home pr_id pr repo wt rc
  home=$(make_home held-merge-entrypoints)
  configure_merged_github "$home"

  pr_id=sample-held-pr-entrypoint
  pr=https://github.com/sample/sample/pull/31
  repo="$home/projects/sample-pr"
  wt="$home/projects/$pr_id"
  fm_git_worktree "$repo" "$wt" "fm/$pr_id"
  tasks_in "$home" add "$pr_id" "Ship the held pull request" --kind ship \
    --repo sample --start >/dev/null || fail "could not create the held PR fixture"
  fm_write_meta "$home/state/$pr_id.meta" \
    "window=firstmate:fm-$pr_id" "endpoint_task_id=$pr_id" "worktree=$wt" \
    "project=$repo" "harness=codex" "kind=ship" "mode=no-mistakes" \
    "pr=$pr" "spawn_gen=fixture-$pr_id"
  run_captain "$home" hold "$pr_id" "${FM_TEST_CALL[@]}" --reason "captain merge approval pending" >/dev/null \
    || fail "could not hold the PR entrypoint fixture"

  # Without the entrypoint guard, this run reaches gh and returns success even
  # though the task is still held for the captain.
  set +e
  run_pr_merge "$home" "$pr_id" "$pr" > "$home/pr.out" 2> "$home/pr.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "the PR merge entrypoint accepted a still-held task"
  assert_no_grep 'pr merge 31 ' "$home/gh.log" \
    "the PR merge entrypoint reached the irreversible forge call for a held task"
  assert_grep "$pr_id is still held for the captain" "$home/pr.err" \
    "the PR merge refusal did not name the held task"
  assert_absent "$home/state/.control-$pr_id.lock" \
    "the refused PR merge left its task control lock held"
  pass "the PR merge entrypoint refuses a captain-held task before merging"
}

test_local_merge_entrypoint_refuses_a_captain_held_task() {
  local home local_id local_repo local_wt before after rc
  home=$(make_home held-local-merge-entrypoint)
  local_id=sample-held-local-entrypoint
  local_repo="$home/projects/sample-local"
  local_wt="$home/projects/$local_id"
  fm_git_worktree "$local_repo" "$local_wt" "fm/$local_id"
  printf 'held local delivery\n' > "$local_wt/local.txt"
  git -C "$local_wt" add local.txt
  git -C "$local_wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' \
    commit -qm 'held local delivery'
  tasks_in "$home" add "$local_id" "Ship the held local change" --kind ship \
    --repo sample --start >/dev/null || fail "could not create the held local fixture"
  fm_write_meta "$home/state/$local_id.meta" \
    "window=firstmate:fm-$local_id" "endpoint_task_id=$local_id" "worktree=$local_wt" \
    "project=$local_repo" "harness=codex" "kind=ship" "mode=local-only" \
    "spawn_gen=fixture-$local_id"
  run_captain "$home" hold "$local_id" "${FM_TEST_CALL[@]}" --reason "captain local merge approval pending" \
    >/dev/null || fail "could not hold the local entrypoint fixture"
  before=$(git -C "$local_repo" rev-parse main)

  # Without the entrypoint guard, this run fast-forwards main while the task
  # still carries the captain hold.
  set +e
  PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-merge-local.sh" "$local_id" \
    > "$home/local.out" 2> "$home/local.err"
  rc=$?
  set -e
  after=$(git -C "$local_repo" rev-parse main)
  [ "$rc" -ne 0 ] || fail "the local merge entrypoint accepted a still-held task"
  [ "$after" = "$before" ] || fail "the local merge entrypoint moved main for a held task"
  assert_grep "$local_id is still held for the captain" "$home/local.err" \
    "the local merge refusal did not name the held task"
  assert_absent "$home/state/.control-$local_id.lock" \
    "the refused local merge left its task control lock held"
  pass "the local merge entrypoint refuses a captain-held task before merging"
}

test_pr_merge_entrypoint_separates_an_unreadable_record_from_an_absent_one() {
  local home id pr rc merge_count
  home=$(make_home missing-pr-authority-record)
  configure_merged_github "$home"
  id=sample-missing-pr-authority
  pr=https://github.com/sample/sample/pull/43
  write_origin_meta "$home" "$id" ship

  # A backlog that exists but cannot be read may hide a live captain hold, so
  # the merge must refuse without reaching the forge.
  chmod 000 "$home/data/backlog.md"
  set +e
  run_pr_merge "$home" "$id" "$pr" > "$home/missing-pr.out" 2> "$home/missing-pr.err"
  rc=$?
  set -e
  chmod 644 "$home/data/backlog.md"
  [ "$rc" -ne 0 ] || fail "the PR merge entrypoint accepted an unreadable captain-hold authority record"
  assert_grep "could not determine whether task $id is still held for the captain" "$home/missing-pr.err" \
    "the PR merge refusal did not name its unreadable authority record"
  assert_no_grep 'pr merge 43 ' "$home/gh.log" \
    "the PR merge entrypoint reached the forge without a readable authority record"

  # A home with no backlog at all records no captain calls, so nothing can be
  # held and the merge proceeds.
  rm "$home/data/backlog.md"
  run_pr_merge "$home" "$id" "$pr" > "$home/absent-pr.out" 2> "$home/absent-pr.err" \
    || fail "the PR merge entrypoint refused a home carrying no backlog"
  merge_count=$(grep -c 'pr merge 43 ' "$home/gh.log" || true)
  [ "$merge_count" -eq 1 ] || fail "the absent backlog did not permit exactly one PR merge"
  pass "the PR merge entrypoint separates an unreadable authority record from an absent one"
}

test_local_merge_entrypoint_separates_an_unreadable_record_from_an_absent_one() {
  local home id repo wt before after rc
  home=$(make_home missing-local-authority-record)
  id=sample-missing-local-authority
  repo="$home/projects/sample-local"
  wt="$home/projects/$id"
  fm_git_worktree "$repo" "$wt" "fm/$id"
  printf 'untracked local delivery\n' > "$wt/local.txt"
  git -C "$wt" add local.txt
  git -C "$wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' \
    commit -qm 'untracked local delivery'
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" "worktree=$wt" \
    "project=$repo" "harness=codex" "kind=ship" "mode=local-only" \
    "spawn_gen=fixture-$id"
  before=$(git -C "$repo" rev-parse main)

  # Unreadable authority record: refuse, and leave the default branch where it was.
  chmod 000 "$home/data/backlog.md"
  set +e
  PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-merge-local.sh" "$id" \
    > "$home/missing-local.out" 2> "$home/missing-local.err"
  rc=$?
  set -e
  chmod 644 "$home/data/backlog.md"
  after=$(git -C "$repo" rev-parse main)
  [ "$rc" -ne 0 ] || fail "the local merge entrypoint accepted an unreadable captain-hold authority record"
  [ "$after" = "$before" ] || fail "the local merge entrypoint moved main without a readable authority record"
  assert_grep "could not determine whether task $id is still held for the captain" "$home/missing-local.err" \
    "the local merge refusal did not name its unreadable authority record"

  # No backlog at all: nothing can be held, so the landing proceeds.
  rm "$home/data/backlog.md"
  PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$ROOT/bin/fm-merge-local.sh" "$id" \
    > "$home/absent-local.out" 2> "$home/absent-local.err" \
    || fail "the local merge entrypoint refused a home carrying no backlog"
  after=$(git -C "$repo" rev-parse main)
  [ "$after" != "$before" ] || fail "the absent backlog did not permit the local merge"
  pass "the local merge entrypoint separates an unreadable authority record from an absent one"
}

test_merge_entrypoints_validate_identity_and_state_before_locking() {
  local home pr_state local_state bad_id rc
  home=$(make_home invalid-merge-entrypoint-inputs)
  configure_merged_github "$home"

  pr_state="$home/missing-pr-state"
  set +e
  fm_run_timed 2 env PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$pr_state" \
    "$ROOT/bin/fm-pr-merge.sh" sample-missing-pr-state \
    https://github.com/sample/sample/pull/41 \
    > "$home/missing-pr-state.out" 2> "$home/missing-pr-state.err"
  rc=$?
  set -e
  # Without pre-lock state validation, the lock library creates the missing
  # directory before the entrypoint discovers that no task record exists.
  [ "$rc" -ne 124 ] || fail "the PR merge waited forever for a missing state directory"
  [ "$rc" -ne 0 ] || fail "the PR merge accepted a missing state directory"
  assert_absent "$pr_state" "the PR merge created a missing state directory while refusing"
  assert_grep "state directory is not a real directory" "$home/missing-pr-state.err" \
    "the PR merge did not identify its missing state directory"

  local_state="$home/missing-local-state"
  set +e
  fm_run_timed 2 env PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$local_state" \
    "$ROOT/bin/fm-merge-local.sh" sample-missing-local-state \
    > "$home/missing-local-state.out" 2> "$home/missing-local-state.err"
  rc=$?
  set -e
  # Without pre-lock state validation, the lock library creates the missing
  # directory before the entrypoint discovers that no task record exists.
  [ "$rc" -ne 124 ] || fail "the local merge waited forever for a missing state directory"
  [ "$rc" -ne 0 ] || fail "the local merge accepted a missing state directory"
  assert_absent "$local_state" "the local merge created a missing state directory while refusing"
  assert_grep "state directory is not a real directory" "$home/missing-local-state.err" \
    "the local merge did not identify its missing state directory"

  bad_id=sample/bad-local-id
  set +e
  fm_run_timed 2 env PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    "$ROOT/bin/fm-merge-local.sh" "$bad_id" \
    > "$home/bad-local-id.out" 2> "$home/bad-local-id.err"
  rc=$?
  set -e
  # Without canonical ID validation, the slash creates a nested lock path whose
  # absent parent makes the blocking acquisition retry until the bound expires.
  [ "$rc" -ne 124 ] || fail "the local merge waited forever on a slash-containing task id"
  [ "$rc" -eq 2 ] || fail "the local merge returned $rc instead of rejecting the unsafe task id"
  assert_grep "invalid local merge request" "$home/bad-local-id.err" \
    "the local merge did not identify the unsafe task id"
  assert_absent "$home/state/.control-sample" \
    "the unsafe task id constructed a nested task control path"
  pass "merge entrypoints reject unsafe identities and absent state before locking"
}

test_merge_entrypoints_refuse_a_reused_task_incarnation() {
  local home id pr old_repo old_wt new_repo new_wt teardown_pid merge_pid
  local teardown_ready teardown_release merge_ready merge_release teardown_rc merge_rc
  local local_home local_id local_old_repo local_old_wt local_new_repo local_new_wt
  local local_teardown_pid local_merge_pid local_teardown_ready local_teardown_release
  local local_merge_ready local_merge_release local_teardown_rc local_merge_rc before after
  local real_perl real_sleep
  real_perl=$(command -v perl)
  real_sleep=$(command -v sleep)

  home=$(make_home reused-pr-incarnation)
  configure_merged_github "$home"
  install_reused_task_barriers "$home"
  id=sample-reused-pr-incarnation
  pr=https://github.com/sample/sample/pull/42
  old_repo="$home/projects/sample-reused-pr-old"
  old_wt="$home/projects/$id"
  fm_git_worktree "$old_repo" "$old_wt" "fm/$id"
  tasks_in "$home" add "$id" "Ship the original pull request" --kind ship \
    --repo sample --start >/dev/null || fail "could not create the original PR task"
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" "worktree=$old_wt" \
    "project=$old_repo" "harness=codex" "kind=ship" "mode=no-mistakes" \
    "spawn_gen=original-$id"
  printf 'done: merge ready\n' > "$home/state/$id.status"

  teardown_ready="$home/reuse-teardown-ready"
  teardown_release="$home/reuse-teardown-release"
  merge_ready="$home/reuse-merge-ready"
  merge_release="$home/reuse-merge-release"
  PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" FM_TEST_REUSE_TEARDOWN=1 \
    FM_TEST_REUSE_TEARDOWN_ONCE="$home/reuse-teardown-once" \
    FM_TEST_REUSE_TEARDOWN_READY="$teardown_ready" \
    FM_TEST_REUSE_TEARDOWN_RELEASE="$teardown_release" \
    FM_TEST_REAL_PERL="$real_perl" FM_TEST_REAL_SLEEP="$real_sleep" \
    "$TEARDOWN" "$id" --force > "$home/reuse-teardown.out" \
    2> "$home/reuse-teardown.err" &
  teardown_pid=$!
  if ! wait_for_test_file "$teardown_ready" "$teardown_pid"; then
    : > "$teardown_release"
    wait "$teardown_pid" 2>/dev/null || true
    fail "forced PR cleanup did not reach its task-locked synchronization point"
  fi

  FM_TEST_REUSE_MERGE=1 FM_TEST_REUSE_MERGE_ONCE="$home/reuse-merge-once" \
    FM_TEST_REUSE_MERGE_READY="$merge_ready" FM_TEST_REUSE_MERGE_RELEASE="$merge_release" \
    FM_TEST_REAL_PERL="$real_perl" FM_TEST_REAL_SLEEP="$real_sleep" \
    run_pr_merge "$home" "$id" "$pr" > "$home/reuse-merge.out" \
    2> "$home/reuse-merge.err" &
  merge_pid=$!
  if ! wait_for_test_file "$merge_ready" "$merge_pid"; then
    : > "$teardown_release"
    : > "$merge_release"
    wait "$teardown_pid" 2>/dev/null || true
    wait "$merge_pid" 2>/dev/null || true
    fail "the PR merge did not wait behind forced cleanup"
  fi

  : > "$teardown_release"
  set +e
  wait "$teardown_pid"
  teardown_rc=$?
  set -e
  if [ "$teardown_rc" -ne 0 ]; then
    : > "$merge_release"
    wait "$merge_pid" 2>/dev/null || true
    fail "forced PR cleanup failed before the task could be reused: $(cat "$home/reuse-teardown.err")"
  fi

  new_repo="$home/projects/sample-reused-pr-new"
  new_wt="$home/projects/reused-$id"
  fm_git_worktree "$new_repo" "$new_wt" "fm/$id"
  tasks_in "$home" reopen "$id" >/dev/null || fail "could not reopen the reused PR task"
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" "worktree=$new_wt" \
    "project=$new_repo" "harness=codex" "kind=ship" "mode=no-mistakes" \
    "spawn_gen=replacement-$id"
  tasks_in "$home" start "$id" >/dev/null || fail "could not start the reused PR task"
  : > "$merge_release"
  set +e
  wait "$merge_pid"
  merge_rc=$?
  set -e

  # Without the pre-wait generation capture and locked comparison, the waiter
  # records and merges pull request 42 against the replacement task record.
  [ "$merge_rc" -ne 0 ] || fail "the PR merge accepted a replacement task incarnation"
  assert_no_grep 'pr merge 42 ' "$home/gh.log" \
    "the PR merge reached the forge for a replacement task incarnation"
  assert_grep "changed incarnation while waiting to merge" "$home/reuse-merge.err" \
    "the PR merge did not identify the replacement task incarnation"
  assert_grep "spawn_gen=replacement-$id" "$home/state/$id.meta" \
    "the refused PR merge damaged the replacement task record"
  assert_absent "$home/state/.control-$id.lock" \
    "the reused-incarnation PR refusal left its task control lock held"

  local_home=$(make_home reused-local-incarnation)
  install_reused_task_barriers "$local_home"
  local_id=sample-reused-local-incarnation
  local_old_repo="$local_home/projects/sample-reused-local-old"
  local_old_wt="$local_home/projects/$local_id"
  fm_git_worktree "$local_old_repo" "$local_old_wt" "fm/$local_id"
  printf 'original local delivery\n' > "$local_old_wt/original.txt"
  git -C "$local_old_wt" add original.txt
  git -C "$local_old_wt" -c user.name='Firstmate Tests' \
    -c user.email='tests@example.invalid' commit -qm 'original local delivery'
  tasks_in "$local_home" add "$local_id" "Ship the original local change" --kind ship \
    --repo sample --start >/dev/null || fail "could not create the original local task"
  fm_write_meta "$local_home/state/$local_id.meta" \
    "window=firstmate:fm-$local_id" "endpoint_task_id=$local_id" \
    "worktree=$local_old_wt" "project=$local_old_repo" "harness=codex" \
    "kind=ship" "mode=local-only" "spawn_gen=original-$local_id"
  printf 'done: local merge ready\n' > "$local_home/state/$local_id.status"

  local_teardown_ready="$local_home/reuse-teardown-ready"
  local_teardown_release="$local_home/reuse-teardown-release"
  local_merge_ready="$local_home/reuse-merge-ready"
  local_merge_release="$local_home/reuse-merge-release"
  PATH="$local_home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$local_home" \
    FM_STATE_OVERRIDE="$local_home/state" FM_DATA_OVERRIDE="$local_home/data" \
    FM_CONFIG_OVERRIDE="$local_home/config" FM_TEST_REUSE_TEARDOWN=1 \
    FM_TEST_REUSE_TEARDOWN_ONCE="$local_home/reuse-teardown-once" \
    FM_TEST_REUSE_TEARDOWN_READY="$local_teardown_ready" \
    FM_TEST_REUSE_TEARDOWN_RELEASE="$local_teardown_release" \
    FM_TEST_REAL_PERL="$real_perl" FM_TEST_REAL_SLEEP="$real_sleep" \
    "$TEARDOWN" "$local_id" --force > "$local_home/reuse-teardown.out" \
    2> "$local_home/reuse-teardown.err" &
  local_teardown_pid=$!
  if ! wait_for_test_file "$local_teardown_ready" "$local_teardown_pid"; then
    : > "$local_teardown_release"
    wait "$local_teardown_pid" 2>/dev/null || true
    fail "forced local cleanup did not reach its task-locked synchronization point"
  fi

  PATH="$local_home/fakebin:$PATH" FM_TEST_REUSE_MERGE=1 \
    FM_TEST_REUSE_MERGE_ONCE="$local_home/reuse-merge-once" \
    FM_TEST_REUSE_MERGE_READY="$local_merge_ready" \
    FM_TEST_REUSE_MERGE_RELEASE="$local_merge_release" \
    FM_TEST_REAL_PERL="$real_perl" FM_TEST_REAL_SLEEP="$real_sleep" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$local_home" \
    FM_STATE_OVERRIDE="$local_home/state" FM_DATA_OVERRIDE="$local_home/data" \
    FM_CONFIG_OVERRIDE="$local_home/config" \
    "$ROOT/bin/fm-merge-local.sh" "$local_id" > "$local_home/reuse-merge.out" \
    2> "$local_home/reuse-merge.err" &
  local_merge_pid=$!
  if ! wait_for_test_file "$local_merge_ready" "$local_merge_pid"; then
    : > "$local_teardown_release"
    : > "$local_merge_release"
    wait "$local_teardown_pid" 2>/dev/null || true
    wait "$local_merge_pid" 2>/dev/null || true
    fail "the local merge did not wait behind forced cleanup"
  fi

  : > "$local_teardown_release"
  set +e
  wait "$local_teardown_pid"
  local_teardown_rc=$?
  set -e
  if [ "$local_teardown_rc" -ne 0 ]; then
    : > "$local_merge_release"
    wait "$local_merge_pid" 2>/dev/null || true
    fail "forced local cleanup failed before the task could be reused: $(cat "$local_home/reuse-teardown.err")"
  fi

  local_new_repo="$local_home/projects/sample-reused-local-new"
  local_new_wt="$local_home/projects/reused-$local_id"
  fm_git_worktree "$local_new_repo" "$local_new_wt" "fm/$local_id"
  printf 'replacement local delivery\n' > "$local_new_wt/replacement.txt"
  git -C "$local_new_wt" add replacement.txt
  git -C "$local_new_wt" -c user.name='Firstmate Tests' \
    -c user.email='tests@example.invalid' commit -qm 'replacement local delivery'
  before=$(git -C "$local_new_repo" rev-parse main)
  tasks_in "$local_home" reopen "$local_id" >/dev/null \
    || fail "could not reopen the reused local task"
  fm_write_meta "$local_home/state/$local_id.meta" \
    "window=firstmate:fm-$local_id" "endpoint_task_id=$local_id" \
    "worktree=$local_new_wt" "project=$local_new_repo" "harness=codex" \
    "kind=ship" "mode=local-only" "spawn_gen=replacement-$local_id"
  tasks_in "$local_home" start "$local_id" >/dev/null \
    || fail "could not start the reused local task"
  : > "$local_merge_release"
  set +e
  wait "$local_merge_pid"
  local_merge_rc=$?
  set -e
  after=$(git -C "$local_new_repo" rev-parse main)

  # Without the pre-wait generation capture and locked comparison, the waiter
  # fast-forwards the replacement task's branch despite never approving it.
  [ "$local_merge_rc" -ne 0 ] || fail "the local merge accepted a replacement task incarnation"
  [ "$after" = "$before" ] || fail "the local merge moved main for a replacement task incarnation"
  assert_grep "changed incarnation while waiting to merge" "$local_home/reuse-merge.err" \
    "the local merge did not identify the replacement task incarnation"
  assert_grep "spawn_gen=replacement-$local_id" "$local_home/state/$local_id.meta" \
    "the refused local merge damaged the replacement task record"
  assert_absent "$local_home/state/.control-$local_id.lock" \
    "the reused-incarnation local refusal left its task control lock held"
  pass "merge entrypoints refuse a replacement incarnation after waiting for cleanup"
}

test_merge_entrypoints_serialize_forced_teardown_before_task_reads() {
  local home id pr repo wt ready release merge_pid teardown_rc merge_rc real_grep
  local local_home local_id local_repo local_wt local_ready local_release local_pid
  local local_teardown_rc local_merge_rc real_git before after

  home=$(make_home teardown-race-pr-entrypoint)
  configure_merged_github "$home"
  id=sample-teardown-race-pr
  pr=https://github.com/sample/sample/pull/33
  repo="$home/projects/sample-pr-race"
  wt="$home/projects/$id"
  fm_git_worktree "$repo" "$wt" "fm/$id"
  tasks_in "$home" add "$id" "Ship the released pull request" --kind ship \
    --repo sample --start >/dev/null || fail "could not create the PR teardown-race fixture"
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" "worktree=$wt" \
    "project=$repo" "harness=codex" "kind=ship" "mode=no-mistakes" \
    "spawn_gen=fixture-$id"
  printf 'done: merge ready\n' > "$home/state/$id.status"
  run_captain "$home" hold "$id" "${FM_TEST_CALL[@]}" --reason "captain merge approval pending" >/dev/null \
    || fail "could not hold the PR teardown-race fixture"
  printf 'Merge the released pull request.\n' > "$home/race-answer.txt"
  run_captain "$home" answer "$id" --release --decision-file "$home/race-answer.txt" \
    >/dev/null || fail "could not release the PR teardown-race fixture"

  real_grep=$(command -v grep)
  ready="$home/pr-metadata-read-ready"
  release="$home/pr-metadata-read-release"
  cat > "$home/fakebin/grep" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -qxF ] && [ "${2:-}" = "pr=${FM_TEST_RACE_PR_URL:-}" ] \
    && [ "${3:-}" = "${FM_TEST_RACE_PR_META:-}" ]; then
  "$FM_TEST_REAL_GREP" "$@" || exit $?
  : > "$FM_TEST_RACE_READY"
  while [ ! -e "$FM_TEST_RACE_RELEASE" ]; do sleep 0.01; done
  exit 0
fi
exec "$FM_TEST_REAL_GREP" "$@"
SH
  chmod +x "$home/fakebin/grep"
  FM_TEST_REAL_GREP="$real_grep" FM_TEST_RACE_PR_URL="$pr" \
    FM_TEST_RACE_PR_META="$home/state/$id.meta" FM_TEST_RACE_READY="$ready" \
    FM_TEST_RACE_RELEASE="$release" run_pr_merge "$home" "$id" "$pr" \
    > "$home/race-pr.out" 2> "$home/race-pr.err" &
  merge_pid=$!
  while [ ! -e "$ready" ] && kill -0 "$merge_pid" 2>/dev/null; do
    sleep 0.5
  done
  if [ ! -e "$ready" ]; then
    : > "$release"
    wait "$merge_pid" 2>/dev/null || true
    cat "$home/race-pr.err" >&2
    fail "the PR merge did not reach the post-metadata synchronization point"
  fi
  set +e
  PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$TEARDOWN" "$id" --force \
    > "$home/race-pr-teardown.out" 2> "$home/race-pr-teardown.err"
  teardown_rc=$?
  set -e
  : > "$release"
  wait "$merge_pid"
  merge_rc=$?

  # Without early lock ownership, forced cleanup succeeds after metadata is
  # recorded, and the resumed forge call merges work whose task was retired.
  [ "$teardown_rc" -ne 0 ] \
    || fail "forced cleanup retired the task between PR metadata recording and merge"
  assert_grep "another lifecycle action is already running for task $id" \
    "$home/race-pr-teardown.err" \
    "PR cleanup was not refused by the merge's task control lock"
  [ "$merge_rc" -eq 0 ] || fail "the serialized PR merge failed after cleanup was refused"
  assert_present "$home/state/$id.meta" "the refused PR cleanup removed task metadata"
  assert_grep 'pr merge 33 ' "$home/gh.log" \
    "the serialized PR merge did not reach the forge after cleanup was refused"

  local_home=$(make_home teardown-race-local-entrypoint)
  local_id=sample-teardown-race-local
  local_repo="$local_home/projects/sample-local-race"
  local_wt="$local_home/projects/$local_id"
  fm_git_worktree "$local_repo" "$local_wt" "fm/$local_id"
  printf 'serialized local delivery\n' > "$local_wt/local.txt"
  git -C "$local_wt" add local.txt
  git -C "$local_wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' \
    commit -qm 'serialized local delivery'
  tasks_in "$local_home" add "$local_id" "Ship the released local change" --kind ship \
    --repo sample --start >/dev/null || fail "could not create the local teardown-race fixture"
  fm_write_meta "$local_home/state/$local_id.meta" \
    "window=firstmate:fm-$local_id" "endpoint_task_id=$local_id" "worktree=$local_wt" \
    "project=$local_repo" "harness=codex" "kind=ship" "mode=local-only" \
    "spawn_gen=fixture-$local_id"
  printf 'done: local merge ready\n' > "$local_home/state/$local_id.status"
  run_captain "$local_home" hold "$local_id" "${FM_TEST_CALL[@]}" \
    --reason "captain local merge approval pending" >/dev/null \
    || fail "could not hold the local teardown-race fixture"
  printf 'Land the released local change.\n' > "$local_home/race-answer.txt"
  run_captain "$local_home" answer "$local_id" --release \
    --decision-file "$local_home/race-answer.txt" >/dev/null \
    || fail "could not release the local teardown-race fixture"

  real_git=$(command -v git)
  local_ready="$local_home/local-validation-ready"
  local_release="$local_home/local-validation-release"
  cat > "$local_home/fakebin/git" <<'SH'
#!/usr/bin/env bash
# Pause at the actual write boundary after validation, independent of how
# the integration tip was read or formatted.
if [ "${1:-}" = -C ] && [ "${2:-}" = "$FM_TEST_RACE_REPO" ] &&
   [ "${3:-} ${4:-}" = 'merge --ff-only' ]; then
  : > "$FM_TEST_RACE_READY"
  while [ ! -e "$FM_TEST_RACE_RELEASE" ]; do sleep 0.01; done
fi
exec "$FM_TEST_REAL_GIT" "$@"
SH
  chmod +x "$local_home/fakebin/git"
  before=$(git -C "$local_repo" rev-parse main)
  PATH="$local_home/fakebin:$PATH" FM_TEST_REAL_GIT="$real_git" \
    FM_TEST_RACE_REPO="$local_repo" FM_TEST_RACE_READY="$local_ready" \
    FM_TEST_RACE_RELEASE="$local_release" FM_ROOT_OVERRIDE="$ROOT" \
    FM_HOME="$local_home" FM_STATE_OVERRIDE="$local_home/state" \
    FM_DATA_OVERRIDE="$local_home/data" FM_CONFIG_OVERRIDE="$local_home/config" \
    "$ROOT/bin/fm-merge-local.sh" "$local_id" \
    > "$local_home/race-local.out" 2> "$local_home/race-local.err" &
  local_pid=$!
  while [ ! -e "$local_ready" ] && kill -0 "$local_pid" 2>/dev/null; do
    sleep 0.5
  done
  if [ ! -e "$local_ready" ]; then
    : > "$local_release"
    wait "$local_pid" 2>/dev/null || true
    cat "$local_home/race-local.err" >&2
    fail "the local merge did not reach the post-validation synchronization point"
  fi
  set +e
  PATH="$local_home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$local_home" \
    FM_STATE_OVERRIDE="$local_home/state" FM_DATA_OVERRIDE="$local_home/data" \
    FM_CONFIG_OVERRIDE="$local_home/config" "$TEARDOWN" "$local_id" --force \
    > "$local_home/race-local-teardown.out" 2> "$local_home/race-local-teardown.err"
  local_teardown_rc=$?
  set -e
  : > "$local_release"
  wait "$local_pid"
  local_merge_rc=$?
  after=$(git -C "$local_repo" rev-parse main)

  # Without early lock ownership, forced cleanup succeeds after validation and
  # the resumed fast-forward lands work whose task was already retired.
  [ "$local_teardown_rc" -ne 0 ] \
    || fail "forced cleanup retired the task between local validation and merge"
  assert_grep "another lifecycle action is already running for task $local_id" \
    "$local_home/race-local-teardown.err" \
    "local cleanup was not refused by the merge's task control lock"
  [ "$local_merge_rc" -eq 0 ] || fail "the serialized local merge failed after cleanup was refused"
  [ "$after" != "$before" ] || fail "the serialized local merge did not fast-forward main"
  assert_present "$local_home/state/$local_id.meta" \
    "the refused local cleanup removed task metadata"
  pass "merge entrypoints own task state before forced cleanup can retire it"
}

# No regression covers a re-hold after a merge lands and before cleanup because
# that accepted window spans two separate lifecycle owners.
# Queued forge merges are also uncovered because they land asynchronously after
# the local merge command and its task control lock have returned.
test_released_merge_passes_the_entrypoint_and_lands() {
  local home id pr repo wt show json
  home=$(make_home released-merge-entrypoint)
  configure_merged_github "$home"
  id=sample-released-merge
  pr=https://github.com/sample/sample/pull/32
  repo="$home/projects/sample-released"
  wt="$home/projects/$id"
  fm_git_worktree "$repo" "$wt" "fm/$id"
  tasks_in "$home" add "$id" "Ship the approved pull request" --kind ship \
    --repo sample --start >/dev/null || fail "could not create the released merge fixture"
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" "worktree=$wt" \
    "project=$repo" "harness=codex" "kind=ship" "mode=no-mistakes" \
    "pr=$pr" "spawn_gen=fixture-$id"
  printf 'done: merge ready\n' > "$home/state/$id.status"
  run_captain "$home" hold "$id" "${FM_TEST_CALL[@]}" --reason "captain merge approval pending" >/dev/null \
    || fail "could not hold the released merge fixture"
  printf 'Merge the approved pull request.\n' > "$home/merge-answer.txt"
  run_captain "$home" answer "$id" --release \
    --decision-file "$home/merge-answer.txt" >/dev/null \
    || fail "could not release the approved merge"
  show=$(tasks_in "$home" show "$id" --full) || fail "the released merge task disappeared"
  assert_not_contains "$show" "hold_kind: captain" \
    "the approved merge remained captain-held after its release"
  run_pr_merge "$home" "$id" "$pr" > "$home/merge.out" 2> "$home/merge.err" \
    || fail "the released merge was refused: $(cat "$home/merge.err")"
  PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$TEARDOWN" "$id" --force \
    > "$home/teardown.out" 2> "$home/teardown.err" \
    || fail "the released merge cleanup failed: $(cat "$home/teardown.err")"
  json=$(run_bearings "$home") || fail "Bearings failed after the released merge lifecycle"
  printf '%s' "$json" | jq -e --arg id "$id" --arg pr "$pr" \
    '.landed | any(.id == $id and .artifact == $pr)' >/dev/null \
    || fail "the released merge was absent from Recently Landed: $json"
  pass "a released merge passes the guarded entrypoint and remains recently landed"
}

# "Cannot tell" is not permission to close. A ship row has no separate
# inventory gate ahead of the close, so the predicate itself must refuse before
# any destructive step when the hold cannot be read.
test_teardown_refuses_a_ship_when_the_captain_hold_cannot_be_read() {
  local home id rc show
  home=$(make_home teardown-ship-hold-read-error)
  id=sample-unreadable-ship-hold
  tasks_in "$home" add "$id" "Ship the sample change" --kind ship \
    --repo sample --start >/dev/null || fail "could not create the unreadable-hold fixture"
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" "worktree=$home/projects/missing-$id" \
    "project=$home/projects/sample" "harness=codex" "kind=ship" "mode=direct-PR" \
    "spawn_gen=fixture-$id"
  printf 'done: PR https://github.com/sample/sample/pull/7\n' > "$home/state/$id.status"
  run_captain "$home" hold "$id" "${FM_TEST_CALL[@]}" --reason "captain must approve the sample change" >/dev/null \
    || fail "could not hold the ship fixture for the captain"
  cat > "$home/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = show ] && [ "${2:-}" = "${TASKS_AXI_FAIL_SHOW_ID:-}" ]; then
  printf 'error: temporary backlog read failure\n' >&2
  exit 75
fi
exec "${REAL_TASKS_AXI:?}" "$@"
SH
  chmod +x "$home/fakebin/tasks-axi"

  set +e
  PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" \
    TASKS_AXI_FAIL_SHOW_ID="$id" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$TEARDOWN" "$id" --force \
    > "$home/teardown.out" 2> "$home/teardown.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "cleanup treated an unreadable captain hold as permission to close"
  assert_present "$home/state/$id.meta" "read uncertainty must refuse before removing the task record"
  assert_absent "$home/state/$id.backlog-close" "read uncertainty staged a pending transition anyway"
  show=$(tasks_in "$home" show "$id" --full) || fail "the unreadable captain-held row disappeared"
  assert_contains "$show" "state: in_flight" "read uncertainty allowed cleanup to move the row"
  assert_contains "$show" "hold_kind: captain" "read uncertainty dropped the captain hold"
  assert_grep "could not be read" "$home/teardown.err" "cleanup did not explain the refusal"
  assert_grep "temporary backlog read failure" "$home/teardown.err" \
    "the underlying captain-hold read failure was hidden"
  pass "cleanup refuses a ship row when its captain hold cannot be read"
}

# A shown scalar field is a JSON-encoded bare string, and JSON::PP accepts one
# only when allow_nonref is on. Recent releases default it on, so this case
# forces the older default back off for every perl the command spawns - the same
# rejection a host with JSON::PP 2.27202 produces - then drives both paths that
# read a body back: holding a task for the captain, and the cleanup that retains
# a captain-held row with its deliverable.
test_hold_decodes_a_bare_scalar_body_without_the_nonref_default() {
  local home shim id show probe scout
  home=$(make_home nonref-default)
  shim="$home/no-nonref-default"
  mkdir -p "$shim"
  cat > "$shim/FmNoNonrefDefault.pm" <<'PM'
package FmNoNonrefDefault;
require JSON::PP;
my $new = \&JSON::PP::new;
{
  no warnings 'redefine';
  *JSON::PP::new = sub { my $self = $new->(@_); $self->allow_nonref(0); $self };
}
1;
PM

  # Without this the case would pass on any decode path at all, including the
  # one this regression exists to catch.
  probe=$(printf '%s' '"probe"' | PERL5LIB="$shim" PERL5OPT=-MFmNoNonrefDefault \
    perl -MJSON::PP -e 'local $/; eval { decode_json(<STDIN>) };
      print $@ ? "rejects" : "accepts";')
  [ "$probe" = rejects ] \
    || fail "the simulated older default still accepted a bare scalar"

  id=sample-nonref-body
  tasks_in "$home" add "$id" "Work carrying a body" --kind ship --repo sample \
    --body 'First line of the plan.' >/dev/null \
    || fail "could not create the task carrying a body"
  PERL5LIB="$shim" PERL5OPT=-MFmNoNonrefDefault \
    run_captain "$home" hold "$id" "${FM_TEST_CALL[@]}" --reason "captain go needed" >/dev/null \
    || fail "a captain hold failed where allow_nonref is not on by default"
  show=$(tasks_in "$home" show "$id" --full) || fail "the held row disappeared"
  assert_contains "$show" "hold_kind: captain" "the hold lost its captain kind"
  assert_contains "$show" "Captain hold set:" "the hold lost its hold-set stamp"
  assert_contains "$show" "First line of the plan." "the hold lost the original body"

  # Cleanup reads the same body back to append the finished work's deliverable.
  scout=sample-nonref-scout
  mkdir -p "$home/data/$scout"
  tasks_in "$home" add "$scout" "Investigate the sample body decode" --kind scout \
    --repo sample --start >/dev/null || fail "could not create the investigation fixture"
  write_origin_meta "$home" "$scout"
  printf 'done: report complete\n' > "$home/state/$scout.status"
  printf '# Sample body decode\n\nOne captain choice remains.\n' \
    > "$home/data/$scout/report.md"
  run_captain "$home" hold "$scout" "${FM_TEST_CALL[@]}" --reason "captain must choose" >/dev/null \
    || fail "could not hold the investigation for the captain"
  complete_through_sibling "$home" "$scout" >/dev/null \
    || fail "the completion gate failed with the origin as its own captain call"
  PERL5LIB="$shim" PERL5OPT=-MFmNoNonrefDefault \
    run_teardown "$home" "$scout" > "$home/nonref.out" 2> "$home/nonref.err" \
    || fail "cleanup of a captain-held row failed where allow_nonref is not on by default: $(cat "$home/nonref.err")"
  show=$(tasks_in "$home" show "$scout" --full) || fail "the retained row disappeared"
  assert_contains "$show" "hold_kind: captain" "cleanup dropped the captain hold"
  assert_contains "$show" "Deliverable of the finished work: report data/$scout/report.md" \
    "cleanup lost the deliverable it could not decode a body to append to"
  assert_contains "$show" "Captain hold set:" "cleanup lost the hold-set stamp"
  pass "both body-decoding paths work without the allow_nonref default"
}

# Cleanup rewrites a captain-held row's body to append the finished work's
# deliverable, so every byte of that body has to survive the decode. The
# assertions below are on bytes, not characters: a decoder that prints a
# character string to a stream with no :raw layer emits a codepoint at or below
# U+00FF as one latin-1 byte, which is not valid UTF-8, and the comparison of
# decoded strings would not notice.
#
# The two characters go in separate rows on purpose. A string that holds any
# character above U+00FF is printed as UTF-8 whatever the layer, so mixing them
# in one body hides the latin-1 case entirely.

# Take one captain-held row carrying <body> all the way through cleanup, which
# is the path that reads the body back to append the deliverable.
retain_row_with_body() {  # <home> <id> <body>
  local home=$1 id=$2 body=$3
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Investigate the sample body bytes" --kind scout \
    --repo sample --start >/dev/null || fail "could not create the fixture for $id"
  write_origin_meta "$home" "$id"
  printf 'done: report complete\n' > "$home/state/$id.status"
  printf '# Sample body bytes\n\nOne captain choice remains.\n' > "$home/data/$id/report.md"
  tasks_in "$home" update "$id" --body "$body" >/dev/null \
    || fail "could not give $id a body carrying non-ASCII characters"
  run_captain "$home" hold "$id" "${FM_TEST_CALL[@]}" --reason "captain must choose" >/dev/null \
    || fail "could not hold $id for the captain"
  complete_through_sibling "$home" "$id" >/dev/null \
    || fail "the completion gate failed for $id"
  run_teardown "$home" "$id" > "$home/$id.out" 2> "$home/$id.err" \
    || fail "cleanup of captain-held $id failed: $(cat "$home/$id.err")"
}

test_retained_body_keeps_its_utf8_bytes() {
  local home accented wide narrow_id wide_id stored
  home=$(make_home retain-utf8)
  # Built from escapes so this file stays ASCII and the intended bytes are
  # explicit: U+00E9 is the latin-1-representable case, U+2014 the wider one.
  accented=$(printf 'caf\xc3\xa9')
  wide=$(printf '\xe2\x80\x94')
  stored="$home/data/backlog.md"

  # A body whose characters are all at or below U+00FF.
  narrow_id=sample-utf8-narrow
  retain_row_with_body "$home" "$narrow_id" "Prepare the $accented black, no sugar."
  # data/backlog.md is the markdown backend's own persisted artifact, read here
  # for its bytes because the shown field re-encodes them.
  assert_grep "Deliverable of the finished work: report data/$narrow_id/report.md" "$stored" \
    "cleanup did not rewrite the retained body, so nothing decoded it"
  LC_ALL=C grep -qF "$accented" "$stored" \
    || fail "the retained body lost the UTF-8 bytes of a character at or below U+00FF"
  ! LC_ALL=C grep -q "$(printf '[\xe9]')" "$stored" \
    || fail "the retained body holds a lone latin-1 byte, so it is no longer valid UTF-8"

  # A body carrying a character above U+00FF keeps its bytes and stays quiet.
  wide_id=sample-utf8-wide
  retain_row_with_body "$home" "$wide_id" "Prepare it $wide black, no sugar."
  LC_ALL=C grep -qF "$wide" "$stored" \
    || fail "the retained body lost the UTF-8 bytes of a character above U+00FF"
  assert_no_grep "Wide character" "$home/$wide_id.err" \
    "cleanup warned about a wide character instead of writing raw bytes"

  pass "cleanup preserves every byte of a retained body's non-ASCII characters"
}

# A refused hold must never read as a recorded one. The gate used to accept the
# origin as its own inventory whenever the origin row looked durable, so a hold
# that failed just before `complete <origin> <origin>` left a satisfied gate
# with no captain call recorded.
test_origin_is_never_its_own_inventory_entry() {
  local home id
  home=$(make_home origin-self-inventory)
  id=sample-self-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Investigate sample self review" --kind scout --repo sample --start >/dev/null \
    || fail "could not create the investigation fixture"
  write_origin_meta "$home" "$id"
  printf 'done: report complete\n' > "$home/state/$id.status"
  if run_captain "$home" hold "$id" "${FM_TEST_CALL[@]}" --reason "" >/dev/null 2> "$home/hold.err"; then
    fail "hold accepted an empty reason"
  fi
  if run_captain "$home" complete "$id" "$id" > "$home/self.out" 2> "$home/self.err"; then
    fail "complete accepted the origin as its own inventory after a failed hold"
  fi
  assert_grep "cannot be its own captain-call inventory entry" "$home/self.err" \
    "the refusal does not say why the origin was rejected"
  assert_no_grep "decisions_reviewed=1" "$home/state/$id.meta" \
    "the refused completion recorded an inventory attestation"

  # Holding the origin row itself must not let it vouch for itself either.
  run_captain "$home" hold "$id" "${FM_TEST_CALL[@]}" --reason "captain must choose" >/dev/null \
    || fail "could not hold the origin row"
  if run_captain "$home" complete "$id" "$id" > "$home/held.out" 2> "$home/held.err"; then
    fail "complete accepted a held origin row as its own inventory"
  fi
  pass "complete refuses the origin as its own captain-call inventory"
}

# `hold --origin` records which origin a call was held for, and `complete`
# refuses a task held for a different origin. A hold recorded before that
# record existed, or without --origin, still verifies and is flagged.
test_complete_refuses_an_entry_held_for_another_origin() {
  local home id other o out
  home=$(make_home origin-mismatch)
  id=sample-first-review
  other=sample-second-review
  for o in "$id" "$other"; do
    mkdir -p "$home/data/$o"
    tasks_in "$home" add "$o" "Investigate $o" --kind scout --repo sample --start >/dev/null \
      || fail "could not create the $o fixture"
    write_origin_meta "$home" "$o"
    printf 'done: report complete\n' > "$home/state/$o.status"
  done
  run_captain "$home" hold sample-other-call "${FM_TEST_CALL[@]}" --title "Call for the second review" \
    --reason "captain must decide" --repo sample --origin "$other" >/dev/null \
    || fail "could not hold the call recorded for the second review"
  if run_captain "$home" complete "$id" sample-other-call > "$home/mismatch.out" 2> "$home/mismatch.err"; then
    fail "complete accepted an entry held for a different origin"
  fi
  assert_grep "was held for origin $other, not $id" "$home/mismatch.err" \
    "the refusal does not name both origins"
  assert_no_grep "decisions_reviewed=1" "$home/state/$id.meta" \
    "the refused completion recorded an inventory attestation"

  run_captain "$home" hold sample-own-call "${FM_TEST_CALL[@]}" --title "Call for the first review" \
    --reason "captain must decide" --repo sample --origin "$id" >/dev/null \
    || fail "could not hold the call recorded for the first review"
  out=$(run_captain "$home" complete "$id" sample-own-call) \
    || fail "complete refused an entry held for its own origin"
  assert_not_contains "$out" "no recorded origin" \
    "an entry with a recorded origin was flagged as unrecorded"

  tasks_in "$home" add sample-old-call "Call held before origins were recorded" --kind captain --repo sample >/dev/null \
    || fail "could not create the older call"
  tasks_in "$home" hold sample-old-call --reason "captain must decide" --kind captain >/dev/null \
    || fail "could not hold the older call"
  out=$(run_captain "$home" complete "$other" sample-old-call) \
    || fail "complete refused an older hold with no recorded origin"
  assert_contains "$out" "no recorded origin on: sample-old-call" \
    "an older hold with no recorded origin was not flagged"
  pass "complete refuses an entry held for another origin and flags one with none recorded"
}

test_hold_origins_precede_backend_holds() {
  local home phase timing failure id shown origin until_args=()
  local phases=(new active released) timings=(plain dated) failures=(lookup write hold)
  [ -z "${FM_HOLD_ORIGIN_FAILURE:-}" ] || failures=("$FM_HOLD_ORIGIN_FAILURE")
  [ -z "${FM_HOLD_ORIGIN_PHASE:-}" ] || phases=("$FM_HOLD_ORIGIN_PHASE")
  [ -z "${FM_HOLD_ORIGIN_TIMING:-}" ] || timings=("$FM_HOLD_ORIGIN_TIMING")
  for phase in "${phases[@]}"; do
    for timing in "${timings[@]}"; do
      home=$(make_home "origin-failure-$phase-$timing")
      id=sample-call
      for origin in origin-a origin-b; do
        tasks_in "$home" add "$origin" "Review $origin" --kind scout --repo sample >/dev/null \
          || fail "could not create $origin"
        write_origin_meta "$home" "$origin"
      done
      if [ "$phase" != new ]; then
        run_captain "$home" hold "$id" "${FM_TEST_CALL[@]}" --title "Separate call" --reason "Choose for A" \
          --origin origin-a >/dev/null || fail "could not establish the original association"
      fi
      if [ "$phase" = released ]; then
        printf 'Release this work.\n' > "$home/answer.txt"
        run_captain "$home" answer "$id" --release --decision-file "$home/answer.txt" >/dev/null \
          || fail "could not release the original hold"
      fi
      cat > "$home/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = show ] && [ "${2:-}" = origin-b ] && [ -f "$FM_HOME/fail-lookup" ]; then
  : > "$FM_HOME/lookup-refused"
  printf 'error: origin read failed\ncode: READ_FAILED\n' >&2
  exit 2
fi
if [ "${1:-}" = update ] && [ -f "$FM_HOME/fail-write" ]; then
  previous=''
  for arg in "$@"; do
    if [ "$previous" = --body-file ] && grep -qx 'Captain hold origin: origin-b' "$arg"; then
      : > "$FM_HOME/write-refused"
      exit 9
    fi
    previous=$arg
  done
fi
if [ "${1:-}" = hold ] && [ "${2:-}" != --help ]; then
  "$REAL_TASKS_AXI" show "$2" --full > "$FM_HOME/before-backend-hold" || exit $?
  if [ -f "$FM_HOME/fail-hold" ]; then
    : > "$FM_HOME/hold-refused"
    exit 9
  fi
fi
exec "$REAL_TASKS_AXI" "$@"
SH
      chmod +x "$home/fakebin/tasks-axi"
      until_args=()
      [ "$timing" != dated ] || until_args=(--until 2099-01-01)
      for failure in "${failures[@]}"; do
        : > "$home/fail-$failure"
        if run_captain "$home" hold "$id" "${FM_TEST_CALL[@]}" --title "Separate call" --reason "Choose for B" \
          --origin origin-b ${until_args[@]+"${until_args[@]}"} > "$home/hold.out" 2> "$home/hold.err"; then
          fail "$phase $timing hold succeeded despite an origin $failure failure"
        fi
        assert_present "$home/$failure-refused" "the failure did not reach the origin $failure"
        if [ "$failure" = hold ]; then
          assert_present "$home/before-backend-hold" "$phase $timing failure never reached the backend hold"
          assert_grep 'Captain hold origin: origin-b' "$home/before-backend-hold" \
            "the failed backend hold did not see the new association"
          rm "$home/before-backend-hold"
        else
          assert_absent "$home/before-backend-hold" "$phase $timing origin $failure failure reached the backend hold"
        fi
        shown=$(tasks_in "$home" show "$id" --full)
        assert_not_contains "$shown" 'Captain hold origin: origin-b' \
          "$phase $timing origin $failure failure published the new association"
        if [ "$phase" = active ]; then
          assert_contains "$shown" 'held: yes' "an origin $failure failure lifted an existing hold"
        else
          assert_contains "$shown" 'held: no' "$phase $timing origin $failure failure left the task held"
        fi
        if [ "$phase" != new ]; then
          assert_contains "$shown" 'Captain hold origin: origin-a' \
            "$phase $timing origin $failure failure lost the original association"
        fi
        rm "$home/fail-$failure"
        if [ "$phase" = new ] && run_captain "$home" complete origin-a "$id" \
          > "$home/unrelated.out" 2> "$home/unrelated.err"; then
          fail "$timing origin $failure failure satisfied an unrelated inventory"
        fi
        if run_captain "$home" complete origin-b "$id" > "$home/complete.out" 2> "$home/complete.err"; then
          fail "$phase $timing origin $failure failure satisfied completion for B"
        fi
        printf 'decisions_reviewed=1\ndecision_keys=%s\n' "$id" >> "$home/state/origin-b.meta"
        if run_captain "$home" verify origin-b > "$home/verify.out" 2> "$home/verify.err"; then
          fail "$phase $timing origin $failure failure verified an inventory for B"
        fi
        if [ "$phase" != new ]; then
          run_captain "$home" complete origin-a "$id" >/dev/null \
            || fail "$phase $timing origin $failure failure invalidated completion for A"
          run_captain "$home" verify origin-a >/dev/null \
            || fail "$phase $timing origin $failure failure invalidated verification for A"
        fi
      done
      run_captain "$home" hold "$id" "${FM_TEST_CALL[@]}" --reason "Choose for B" --origin origin-b \
        ${until_args[@]+"${until_args[@]}"} >/dev/null || fail "$phase $timing successful retry failed"
      assert_present "$home/before-backend-hold" "the successful retry did not reach the backend hold"
      shown=$(cat "$home/before-backend-hold")
      assert_contains "$shown" 'Captain hold origin: origin-b' "the backend hold ran before the new origin was recorded"
      assert_not_contains "$shown" 'Captain hold origin: origin-a' "the backend hold ran with the old association"
      shown=$(tasks_in "$home" show "$id" --full)
      assert_contains "$shown" 'held: yes' "the successful retry did not hold the task"
      assert_contains "$shown" 'Captain hold origin: origin-b' "a successful hold lost its association"
      assert_not_contains "$shown" 'Captain hold origin: origin-a' "a successful hold retained the old association"
      run_captain "$home" complete origin-b "$id" >/dev/null \
        || fail "a successful hold could not complete B"
      run_captain "$home" verify origin-b >/dev/null || fail "a successful hold could not verify B"
      if run_captain "$home" complete origin-a "$id" >/dev/null 2> "$home/old-origin.err"; then
        fail "a successful reassociation still certified A"
      fi
    done
  done
  pass "new, active, and released holds require the origin first with and without deferral"
}

test_historical_self_inventory_has_workable_repair() {
  local home origin=sample-review keep=retained-call replacement=repair-call meta before out
  home=$(make_home historical-self-inventory)
  run_captain "$home" hold "$origin" "${FM_TEST_CALL[@]}" --title "Old review call" --reason "Choose" >/dev/null \
    || fail "could not create the historical origin"
  write_origin_meta "$home" "$origin"
  for out in "$keep" "$replacement"; do
    run_captain "$home" hold "$out" "${FM_TEST_CALL[@]}" --title "Call $out" --reason "Choose" --origin "$origin" >/dev/null \
      || fail "could not create $out"
  done
  meta="$home/state/$origin.meta"
  printf 'decisions_reviewed=1\ndecision_keys=%s,%s\n' "$origin" "$keep" >> "$meta"
  before=$(cat "$meta")
  for out in "$replacement" --none; do
    if run_captain "$home" complete "$origin" "$out" > "$home/complete.out" 2> "$home/complete.err"; then
      fail "complete accepted the historical self-inventory"
    fi
    assert_grep "historical decision_keys in $meta still contains $origin" "$home/complete.err" \
      "the historical refusal did not identify the persisted entry"
    assert_grep 'replace only' "$home/complete.err" "the refusal omitted the repair instruction"
  done
  if run_captain "$home" verify "$origin" > "$home/verify.out" 2> "$home/verify.err"; then
    fail "verify accepted the historical self-inventory"
  fi
  assert_grep "historical decision_keys in $meta still contains $origin" "$home/verify.err" \
    "verify omitted the historical repair instruction"
  assert_equals "$before" "$(cat "$meta")" "refusing a historical inventory changed it"
  sed "s/^decision_keys=$origin,$keep$/decision_keys=$replacement,$keep/" "$meta" > "$meta.repaired"
  mv "$meta.repaired" "$meta"
  run_captain "$home" complete "$origin" "$replacement" >/dev/null \
    || fail "the documented historical repair did not allow completion"
  run_captain "$home" verify "$origin" >/dev/null || fail "the repaired inventory did not verify"
  assert_equals "decision_keys=$replacement,$keep" "$(grep '^decision_keys=' "$meta" | tail -1)" \
    "repair lost a sibling inventory entry"
  if run_captain "$home" complete "$origin" "$origin" >/dev/null 2> "$home/self.err"; then
    fail "repair allowed a new self-inventory"
  fi
  pass "historical self-inventories name a workable repair that preserves sibling entries"
}

test_inventory_compares_backend_identities() {
  local home origin entry shown before
  home=$(make_home backend-identities)
  run_captain "$home" hold fm-o "${FM_TEST_CALL[@]}" --title "Origin" --reason "Choose" >/dev/null \
    || fail "could not create the canonical origin"
  tasks_in "$home" add fm-other "Other origin" --kind scout --repo sample >/dev/null \
    || fail "could not create the other origin"
  cat > "$home/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = show ] && [ "${2:-}" = o ] && [ -f "$FM_HOME/fail-identity" ]; then
  printf 'error: origin read failed\ncode: READ_FAILED\n' >&2
  exit 2
fi
if [ "$#" -ge 2 ]; then
  case "$2" in
    o|call|other) set -- "$1" "fm-$2" "${@:3}" ;;
  esac
fi
exec "$REAL_TASKS_AXI" "$@"
SH
  chmod +x "$home/fakebin/tasks-axi"
  for origin in fm-o o; do
    for entry in fm-o o; do
      write_origin_meta "$home" "$origin"
      if run_captain "$home" complete "$origin" "$entry" > "$home/self.out" 2> "$home/self.err"; then
        fail "complete accepted aliased self-inventory $origin/$entry"
      fi
      assert_grep 'cannot be its own captain-call inventory entry' "$home/self.err" \
        "the alias refusal did not identify self-inventory"
      printf 'decisions_reviewed=1\ndecision_keys=%s\n' "$entry" >> "$home/state/$origin.meta"
      if run_captain "$home" verify "$origin" > "$home/verify.out" 2> "$home/verify.err"; then
        fail "verify accepted aliased self-inventory $origin/$entry"
      fi
      assert_grep 'historical decision_keys' "$home/verify.err" "the alias repair diagnostic was missing"
    done
    write_origin_meta "$home" "$origin"
  done
  run_captain "$home" hold fm-call "${FM_TEST_CALL[@]}" --title "Separate call" --reason "Choose" --origin o >/dev/null \
    || fail "could not hold a call using the origin alias"
  shown=$(tasks_in "$home" show fm-call --full)
  assert_contains "$shown" 'Captain hold origin: fm-o' "hold did not store the backend origin identity"
  printf '%s\n' "$shown" | sed -n 's/^  body: //p' | jq -r . \
    | sed 's/^Captain hold origin: fm-o$/Captain hold origin: o/' > "$home/legacy-origin.txt"
  tasks_in "$home" update fm-call --body-file "$home/legacy-origin.txt" >/dev/null \
    || fail "could not create a legacy stored alias"
  for origin in fm-o o; do
    for entry in fm-call call; do
      run_captain "$home" complete "$origin" "$entry" >/dev/null \
        || fail "complete refused equivalent origin spellings for $origin/$entry"
      run_captain "$home" verify "$origin" >/dev/null \
        || fail "verify refused equivalent origin spellings for $origin/$entry"
    done
  done
  for origin in fm-other other; do
    write_origin_meta "$home" "$origin"
    if run_captain "$home" complete "$origin" call > "$home/other.out" 2> "$home/other.err"; then
      fail "complete accepted another origin through $origin"
    fi
    assert_grep "was held for origin o, not $origin" "$home/other.err" "the alias mismatch was not identified"
    printf 'decisions_reviewed=1\ndecision_keys=call\n' >> "$home/state/$origin.meta"
    if run_captain "$home" verify "$origin" >/dev/null 2> "$home/other-verify.err"; then
      fail "verify accepted another origin through $origin"
    fi
  done
  : > "$home/fail-identity"
  before=$(cat "$home/state/o.meta")
  if run_captain "$home" complete o fm-call >/dev/null 2> "$home/read.err"; then
    fail "an unreadable backend identity was treated as an absent origin"
  fi
  assert_grep 'could not resolve the backend identity of o' "$home/read.err" "the identity read failure was hidden"
  assert_equals "$before" "$(cat "$home/state/o.meta")" "a failed identity read changed the inventory"
  rm "$home/fail-identity"
  write_origin_meta "$home" report-only
  run_captain "$home" hold report-call "${FM_TEST_CALL[@]}" --title "Report call" --reason "Choose" --origin report-only >/dev/null \
    || fail "an origin with metadata but no backlog row could not record a call"
  run_captain "$home" complete report-only report-call >/dev/null \
    || fail "an origin with metadata but no backlog row could not complete"
  run_captain "$home" verify report-only >/dev/null \
    || fail "an origin with metadata but no backlog row could not verify"
  pass "completion and verification compare backend identities for entries and current or stored origins"
}

# tasks-axi refuses parentheses and line breaks in a hold reason and stores the
# rest on one markdown line. The reason is encoded where it is written and
# decoded wherever it is shown, so prose with every awkward character survives.
test_hold_reason_round_trips_awkward_characters() {
  local home id reason stored json shown start verb fields out raw rc raw_rc mode
  local title legacy body quoted_reason quoted_title quoted_legacy expected_reason until_args=()
  local malformed index=0 malformed_reasons=(
    'fm-hold-v1:/w==' 'fm-hold-v1:bm9ydGg=$' 'fm-hold-v1:bm9ydGg' 'fm-hold-v1:Zh=='
  )
  home=$(make_home reason-round-trip)
  title='Investigate literal %28, "fm-hold-v1:bm9ydGg="'
  legacy='Visit https://example.test/%28literal%29 and %0A; fm-hold-v1:bm9ydGg='
  body=$'fm-hold-v1:bm9ydGg=\n  hold_reason: "%28"\n'
  quoted_title=$(jq -cn --arg value "$title" '$value')
  quoted_legacy=$(jq -cn --arg value "$legacy" '$value')
  tasks_in "$home" add sample-legacy-call "$title" --kind captain --repo sample >/dev/null \
    || fail "could not create the legacy call"
  tasks_in "$home" hold sample-legacy-call --reason "$legacy" --kind captain >/dev/null \
    || fail "could not hold the legacy call"
  printf '%s' "$body" > "$home/legacy-body.txt"
  tasks_in "$home" update sample-legacy-call --body-file "$home/legacy-body.txt" >/dev/null \
    || fail "could not write the legacy body"

  # Historical literal reasons are persisted input, not encoder output.
  for malformed in "${malformed_reasons[@]}"; do
    id="sample-malformed-$index"
    index=$((index + 1))
    tasks_in "$home" add "$id" "Historical reason $index" --kind captain --repo sample >/dev/null \
      || fail "could not create $id"
    tasks_in "$home" hold "$id" --reason "$malformed" --kind captain >/dev/null \
      || fail "could not store the historical literal reason"
    for verb in show view; do
      out=$(FM_HOME="$home" "$ROOT/bin/fm-tasks-axi.sh" "$verb" "$id" --full) \
        || fail "public $verb failed on historical literal $malformed"
      raw=$(tasks_in "$home" "$verb" "$id" --full)
      assert_equals "$raw" "$out" "public $verb changed historical literal $malformed"
    done
  done

  for id in sample-reason-call sample-dated-call; do
    until_args=()
    reason=$'  Pick route (north); say "yes" or \'no\' - 100% sure %28x%29, café\t\\slash\r\nSecond line\n\n'
    if [ "$id" = sample-dated-call ]; then
      until_args=(--until 2099-01-01)
      reason='fm-hold-v1:bm9ydGg='
    fi
    quoted_reason=$(jq -cn --arg value "$reason" '$value')
    run_captain "$home" hold "$id" "${FM_TEST_CALL[@]}" --title "$title" --reason "$reason" \
      --repo sample ${until_args[@]+"${until_args[@]}"} >/dev/null \
      || fail "hold refused the reason for $id"
    stored=$(grep "^- \[ \] $id " "$home/data/backlog.md") \
      || fail "the held row is not on one backlog line"
    assert_contains "$stored" "(hold: fm-hold-v1:" "the persisted reason has no encoding marker"
    assert_contains "$stored" "(hold-kind: captain)" "the reason broke the hold-kind tag"

    for verb in show view; do
      out=$(FM_HOME="$home" "$ROOT/bin/fm-tasks-axi.sh" "$verb" "$id") \
        || fail "public $verb failed for $id"
      shown=$(printf '%s\n' "$out" | sed -n 's/^  hold_reason: //p')
      printf '%s\n' "$shown" | jq -e --arg reason "$reason" '. == $reason' >/dev/null \
        || fail "public $verb changed the reason for $id"
      assert_contains "$out" "  title: $quoted_title" "public $verb changed the title"
    done
    for fields in hold_reason,body body,hold_reason,hold_until; do
      out=$(FM_HOME="$home" "$ROOT/bin/fm-tasks-axi.sh" list --fields "$fields") \
        || fail "public list failed with $fields"
      assert_contains "$out" "$quoted_reason" "public list changed the reason with $fields"
      assert_contains "$out" "$quoted_title" "public list changed the title with $fields"
      raw=$(tasks_in "$home" list --fields "$fields" | grep '^  sample-legacy-call,')
      shown=$(printf '%s\n' "$out" | grep '^  sample-legacy-call,')
      assert_equals "$raw" "$shown" "public list changed legacy or unrelated fields"
      for malformed in "${malformed_reasons[@]}"; do
        assert_contains "$out" "$malformed" "public list changed historical literal $malformed"
      done
    done
    json=$(PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
      FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
      "$ROOT/bin/fm-fleet-snapshot.sh" --json) || fail "fleet snapshot failed"
    printf '%s' "$json" | jq -e --arg id "$id" --arg reason "$reason" --arg title "$title" \
      '.backlog.records[] | select(.id == $id) | .hold_reason == $reason and .title == $title' >/dev/null \
      || fail "fleet changed the reason or title for $id"
    printf '%s' "$json" | jq -e --arg reason "$legacy" --arg title "$title" \
      '.backlog.records[] | select(.id == "sample-legacy-call") |
       .hold_reason == $reason and .title == $title and .body_lines[0] == "fm-hold-v1:bm9ydGg="' >/dev/null \
      || fail "fleet changed legacy or unrelated fields"
    for malformed in "${malformed_reasons[@]}"; do
      printf '%s' "$json" | jq -e --arg reason "$malformed" \
        'any(.backlog.records[]; .hold_reason == $reason)' >/dev/null \
        || fail "fleet changed historical literal $malformed"
    done
  done

  out=$(FM_HOME="$home" "$ROOT/bin/fm-tasks-axi.sh" show sample-legacy-call --full)
  raw=$(tasks_in "$home" show sample-legacy-call --full)
  assert_equals "$raw" "$out" "public show changed legacy or unrelated fields"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-tasks-axi.sh" list)
  raw=$(tasks_in "$home" list)
  assert_equals "$raw" "$out" "public list changed output with no reason column"
  for verb in show list; do
    out=$(FM_HOME="$home" "$ROOT/bin/fm-tasks-axi.sh" "$verb" --help)
    raw=$(tasks_in "$home" "$verb" --help)
    assert_equals "$raw" "$out" "public $verb changed help output"
  done
  out=$(FM_HOME="$home" "$ROOT/bin/fm-tasks-axi.sh" show nonexistent-call 2>&1)
  rc=$?
  raw=$(tasks_in "$home" show nonexistent-call 2>&1)
  raw_rc=$?
  [ "$raw_rc" -ne 0 ] || fail "the missing-task fixture unexpectedly exists"
  expect_code "$raw_rc" "$rc" "public show missing task"
  assert_equals "$raw" "$out" "public show changed a read error"

  expected_reason=$'  Pick route (north); say "yes" or \'no\' - 100% sure %28x%29, café\t\\slash\r\nSecond line\n\n'
  quoted_reason=$(jq -cn --arg value "$expected_reason" '$value')
  local modes=(tool manual fallback)
  [ -z "${FM_CAPTAIN_HOLD_REASON_MODE:-}" ] || modes=("$FM_CAPTAIN_HOLD_REASON_MODE")
  for mode in "${modes[@]}"; do
    case "$mode" in
      manual) printf 'manual\n' > "$home/config/backlog-backend" ;;
      fallback)
        rm -f "$home/config/backlog-backend"
        cat > "$home/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = list ]; then
  printf 'read failed: literal %%28 and fm-hold-v1:bm9ydGg=\n' >&2
  exit 1
fi
exec "$REAL_TASKS_AXI" "$@"
SH
        chmod +x "$home/fakebin/tasks-axi"
        ;;
    esac
    start=$(PATH="$home/fakebin:$PATH" REAL_TASKS_AXI="$TASKS_AXI_BIN" FM_HOME="$home" \
      FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
      FM_BOOTSTRAP_NETWORK=skip FM_SESSION_START_TIMEOUT=600 "$ROOT/bin/fm-session-start.sh" 2>&1 || true)
    assert_contains "$start" "$quoted_reason" "startup $mode changed the encoded reason"
    assert_contains "$start" 'Investigate literal %28' "startup $mode changed the title"
    assert_contains "$start" "$legacy" "startup $mode changed the legacy reason"
    assert_contains "$start" '"fm-hold-v1:bm9ydGg="' "startup $mode decoded a reason twice"
    for malformed in "${malformed_reasons[@]}"; do
      assert_contains "$start" "$malformed" "startup $mode changed historical literal $malformed"
    done
    if [ "$mode" = fallback ]; then
      assert_contains "$start" 'read failed: literal %28 and fm-hold-v1:bm9ydGg=' \
        "startup changed unrelated error text"
    fi
  done
  rm -f "$home/fakebin/tasks-axi"
  out=$(PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    "$ROOT/bin/fm-afk-return.sh" check 2>&1 || true)
  assert_contains "$out" "$quoted_reason" "return brief changed the encoded reason"
  assert_contains "$out" "$quoted_title" "return brief changed the title"
  assert_contains "$out" "$quoted_legacy" "return brief changed the legacy reason"
  for malformed in "${malformed_reasons[@]}"; do
    assert_contains "$out" "$malformed" "return brief changed historical literal $malformed"
  done
  pass "marked hold reasons round-trip through public reads, fleet, startup, and return without changing other fields"
}

# Done retention moves an answered captain call into the Done archive, where
# tasks-axi no longer shows it; the completion gate must still count the
# archived answer as durable, and must still refuse an archived close that
# carries no captain answer or an attested call found nowhere.
test_archived_answered_hold_still_satisfies_the_gate() {
  local home id archive
  home=$(make_home archived-answer)
  id=sample-archived-review
  archive="$home/data/done-archive.md"
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Investigate the archived sample" --kind scout --repo sample --start >/dev/null \
    || fail "could not create the archived-answer origin"
  write_origin_meta "$home" "$id"
  printf 'done: report complete\n' > "$home/state/$id.status"
  printf '# Archived sample review\n\nOne captain choice remains.\n' > "$home/data/$id/report.md"
  run_captain "$home" hold sample-archived-call "${FM_TEST_CALL[@]}" --title "Choose the archived option" \
    --reason "captain archived choice pending" --repo sample --origin "$id" >/dev/null \
    || fail "could not register the captain-held task"
  run_captain "$home" complete "$id" sample-archived-call >/dev/null \
    || fail "completion failed before the answer"
  printf 'Captain chose the archived option.\n' > "$home/archived-decision.txt"
  run_captain "$home" answer sample-archived-call --decision-file "$home/archived-decision.txt" >/dev/null \
    || fail "answer could not close the captain-held task"
  run_captain "$home" verify "$id" >/dev/null \
    || fail "the answered captain call did not verify before retention"

  perl -0pi -e 's/done_keep = 10/done_keep = 0/' "$home/.tasks.toml"
  tasks_in "$home" add sample-archived-trigger "Trigger Done retention" --kind ship --repo sample >/dev/null
  tasks_in "$home" "done" sample-archived-trigger >/dev/null \
    || fail "could not trigger Done retention"
  assert_grep "sample-archived-call" "$archive" "Done retention did not archive the answered call"
  if tasks_in "$home" show sample-archived-call >/dev/null 2>&1; then
    fail "the archived call is still shown from the live backlog, so the fixture reproduces nothing"
  fi

  run_captain "$home" verify "$id" >/dev/null 2> "$home/archived-verify.err" \
    || fail "verify refused an answered call Done retention archived: $(cat "$home/archived-verify.err")"
  run_captain "$home" complete "$id" sample-archived-call >/dev/null 2> "$home/archived-complete.err" \
    || fail "complete refused an answered call Done retention archived: $(cat "$home/archived-complete.err")"
  run_teardown "$home" "$id" >/dev/null 2> "$home/archived-teardown.err" \
    || fail "teardown refused a scout whose answered call was archived: $(cat "$home/archived-teardown.err")"

  id=sample-archived-unanswered-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Investigate the unanswered sample" --kind scout --repo sample --start >/dev/null
  write_origin_meta "$home" "$id"
  printf 'done: report complete\n' > "$home/state/$id.status"
  run_captain "$home" hold sample-archived-unanswered-call "${FM_TEST_CALL[@]}" --title "Choose the unanswered option" \
    --reason "captain unanswered choice pending" --repo sample --origin "$id" >/dev/null \
    || fail "could not register the unanswered captain-held task"
  run_captain "$home" complete "$id" sample-archived-unanswered-call >/dev/null \
    || fail "completion failed for the unanswered hold"
  tasks_in "$home" "done" sample-archived-unanswered-call >/dev/null \
    || fail "could not close the unanswered hold out of band"
  assert_grep "sample-archived-unanswered-call" "$archive" \
    "Done retention did not archive the unanswered close"
  if run_captain "$home" verify "$id" > "$home/unanswered-verify.out" 2> "$home/unanswered-verify.err"; then
    fail "verify accepted an archived captain call closed with no recorded answer"
  fi
  if run_teardown "$home" "$id" > "$home/unanswered-teardown.out" 2> "$home/unanswered-teardown.err"; then
    fail "teardown proceeded while an archived captain call had no recorded answer"
  fi
  assert_present "$home/state/$id.meta" "refused teardown removed investigation metadata"

  printf 'decisions_reviewed=1\ndecision_keys=sample-never-held-call\n' >> "$home/state/$id.meta"
  if run_captain "$home" verify "$id" > "$home/missing-verify.out" 2> "$home/missing-verify.err"; then
    fail "verify accepted an attested captain call that exists nowhere"
  fi
  assert_grep "sample-never-held-call" "$home/missing-verify.err" \
    "the refusal did not name the missing captain call"
  pass "an answered captain call archived by Done retention still satisfies the completion gate"
}

# The archive location is not always beside the backlog: tasks-axi honours a
# [markdown] archive set only in the user-level $HOME/.tasks-axi/config.toml, and
# resolves a relative value against the backlog root. The completion gate must
# resolve it the same way, or an answered call retention moved there reads as
# absent and teardown is refused.
test_archived_answer_in_a_user_configured_archive_satisfies_the_gate() {
  local home axi_home archive id
  home=$(make_home archived-answer-userconfig)
  axi_home="$home/axi-home"
  mkdir -p "$axi_home/.tasks-axi"
  # Root config sets no archive, so the location comes only from the user config.
  cat > "$home/.tasks.toml" <<'EOF'
backend = "markdown"

[markdown]
path = "data/backlog.md"
done_keep = 10
EOF
  cat > "$axi_home/.tasks-axi/config.toml" <<'EOF'
[markdown]
archive = "data/relocated-done-archive.md"
EOF
  archive="$home/data/relocated-done-archive.md"
  id=sample-userconfig-review
  mkdir -p "$home/data/$id"
  HOME="$axi_home" tasks_in "$home" add "$id" "Investigate the user-config sample" --kind scout --repo sample --start >/dev/null \
    || fail "could not create the user-config origin"
  write_origin_meta "$home" "$id"
  printf 'done: report complete\n' > "$home/state/$id.status"
  printf '# User-config sample review\n\nOne captain choice remains.\n' > "$home/data/$id/report.md"
  HOME="$axi_home" run_captain "$home" hold sample-userconfig-call "${FM_TEST_CALL[@]}" --title "Choose the relocated option" \
    --reason "captain relocated choice pending" --repo sample --origin "$id" >/dev/null \
    || fail "could not register the captain-held task"
  HOME="$axi_home" run_captain "$home" complete "$id" sample-userconfig-call >/dev/null \
    || fail "completion failed before the answer"
  printf 'Captain chose the relocated option.\n' > "$home/userconfig-decision.txt"
  HOME="$axi_home" run_captain "$home" answer sample-userconfig-call --decision-file "$home/userconfig-decision.txt" >/dev/null \
    || fail "answer could not close the captain-held task"

  perl -0pi -e 's/done_keep = 10/done_keep = 0/' "$home/.tasks.toml"
  HOME="$axi_home" tasks_in "$home" add sample-userconfig-trigger "Trigger Done retention" --kind ship --repo sample >/dev/null
  HOME="$axi_home" tasks_in "$home" "done" sample-userconfig-trigger >/dev/null \
    || fail "could not trigger Done retention"
  assert_present "$archive" "Done retention did not write the user-configured archive"
  assert_grep "sample-userconfig-call" "$archive" \
    "Done retention did not archive the answered call to the user-configured location"
  if HOME="$axi_home" tasks_in "$home" show sample-userconfig-call >/dev/null 2>&1; then
    fail "the archived call is still shown from the live backlog, so the fixture reproduces nothing"
  fi

  HOME="$axi_home" run_captain "$home" verify "$id" >/dev/null 2> "$home/userconfig-verify.err" \
    || fail "verify refused an answered call archived to the user-configured location: $(cat "$home/userconfig-verify.err")"
  HOME="$axi_home" run_captain "$home" complete "$id" sample-userconfig-call >/dev/null 2> "$home/userconfig-complete.err" \
    || fail "complete refused an answered call archived to the user-configured location: $(cat "$home/userconfig-complete.err")"
  HOME="$axi_home" run_teardown "$home" "$id" >/dev/null 2> "$home/userconfig-teardown.err" \
    || fail "teardown refused a scout whose answered call was archived to the user-configured location: $(cat "$home/userconfig-teardown.err")"
  pass "an answered captain call archived to a user-configured location still satisfies the completion gate"
}

# Focused public-intake regressions; all backlog, request, queue, and parent
# records are inside this suite's disposable homes. No notification config is
# installed, so these transitions cannot reach the operator's notification path.
run_fleet_snapshot() {  # <home>
  local home=$1
  PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_SNAPSHOT_NOW=2026-07-14T12:00:00Z \
    "$ROOT/bin/fm-fleet-snapshot.sh" --json
}

hold_route_call() {  # <home> <task-id> [extra hold args...]
  local home=$1 id=$2
  shift 2
  run_captain "$home" hold "$id" --title "Choose the sample route" \
    --reason "captain sample route choice pending" --repo sample --action fixture --category product-design --challenge fixture \
    --question "Which sample route do we take?" \
    --option "north=Go north|Shorter, but steeper" --option "south=Go south" \
    --recommended north --context "Both routes reach the sample camp." \
    --link "data/$id/report.md" "$@"
}

ROUTE_CALL='{"question":"Which sample route do we take?","options":[{"id":"north","label":"Go north","detail":"Shorter, but steeper"},{"id":"south","label":"Go south","detail":null}],"recommended":"north","context":"Both routes reach the sample camp.","link":"data/sample-route-call/report.md"}'

test_structured_call_fields_reach_the_snapshots() {
  local home snap json toon rc
  home=$(make_home structured-call)
  run_captain "$home" hold sample-plain-call --title "Choose the sample plain route" \
    --reason "captain plain route choice pending" --repo sample --action fixture --category captain-only-fact --challenge fixture \
    --no-options "the captain answers this one in words" >/dev/null \
    || fail "a hold with the recorded no-options escape was refused"
  hold_route_call "$home" sample-route-call >/dev/null || fail "hold refused valid structured call fields"
  run_captain "$home" hold sample-dated-call --title "Revisit the sample route" \
    --reason "captain deferred the sample route" --repo sample --action fixture --category product-design --challenge fixture --until 2026-08-01 \
    --question "Revisit the sample route?" --option "yes=Revisit it" --option "no=Drop it" >/dev/null \
    || fail "a deferred hold refused call fields"

  snap=$(run_fleet_snapshot "$home") || fail "fleet snapshot failed with a structured call"
  printf '%s' "$snap" | jq -e --argjson want "$ROUTE_CALL" '
    ([.backlog.records[] | select(.id == "sample-route-call")][0]) as $route
    | ([.backlog.records[] | select(.id == "sample-plain-call")][0]) as $plain
    | $route.call == $want and $route.hold_reason == "captain sample route choice pending"
      and ($plain | has("call") | not) and $plain.hold_reason == "captain plain route choice pending"
  ' >/dev/null || fail "fleet snapshot did not export the call object exactly, or invented one: $snap"

  json=$(run_bearings "$home") || fail "bearings failed with a structured call"
  printf '%s' "$json" | jq -e --argjson want "$ROUTE_CALL" '
    ([.decisions_open[] | select(.id == "sample-route-call")][0]) as $route
    | ([.decisions_open[] | select(.id == "sample-plain-call")][0]) as $plain
    | ([.gates[] | select(.id == "sample-dated-call")][0]) as $dated
    | $route.call == $want
      and $route.summary == "Choose the sample route: captain sample route choice pending"
      and ($plain | has("call") | not)
      and $plain.summary == "Choose the sample plain route: captain plain route choice pending"
      and $dated.call.question == "Revisit the sample route?"
      and $dated.call.options == [{"id":"yes","label":"Revisit it","detail":null},{"id":"no","label":"Drop it","detail":null}]
      and $dated.call.recommended == null and $dated.call.context == null and $dated.call.link == null
  ' >/dev/null || fail "bearings rows did not carry the call object beside the unchanged summary: $json"
  printf '%s' "$json" | jq -e '.decisions_open[0] | has("call") | not' >/dev/null \
    || fail "the fixture no longer leads Captain's Call with a row that has no call: $json"
  toon=$(PATH="$home/fakebin:$PATH" FM_HOME="$home" FM_BEARINGS_NOW=2026-07-14T12:00:00Z "$BEARINGS") \
    || fail "default bearings output failed with mixed call rows"
  assert_contains "$(printf '%s\n' "$toon" | grep -E '^decisions_open\[[0-9]+\]\{')" ",call" \
    "the default Captain's Call table dropped the call column when its first row had none"
  assert_contains "$toon" "Which sample route do we take?" \
    "the default Captain's Call table dropped a later row's call"

  for args in \
    "--option north=Go --option south=Go" \
    "--question Pick --option reconcile=Check --option south=Go" \
    "--question Pick --option north=Go --option north=Again" \
    "--question Pick --option north=Go --option south=Go --recommended east" \
    "--question Pick --option bad/id=Go --option south=Go" \
    "--question Pick --option north --option south=Go"; do
    rc=0
    # shellcheck disable=SC2086  # Each case is a deliberately word-split flag list.
    run_captain "$home" hold sample-refused-call --title "Refused sample call" \
      --reason "captain choice" --repo sample --action fixture --category product-design --challenge fixture $args > "$home/refused.out" 2> "$home/refused.err" || rc=$?
    assert_equals 1 "$rc" "hold accepted invalid call fields: $args"
    assert_no_grep sample-refused-call "$home/data/backlog.md" "an invalid call field still created the task: $args"
  done
  rc=0
  run_captain "$home" hold sample-refused-call --reason "captain choice" --action fixture \
    --category product-design --challenge fixture --question Pick --option > "$home/refused.out" 2> "$home/refused.err" || rc=$?
  assert_equals 1 "$rc" "hold accepted an option without a value"
  assert_grep 'option needs <id>=<label>' "$home/refused.err" "missing option value did not explain the expected syntax"
  assert_absent "$home/data/sample-refused-call" "a missing option value left a call record behind"
  rc=0
  run_captain "$home" hold sample-refused-call --title "Refused sample call" --reason "captain choice" \
    --action fixture --category product-design --challenge fixture --question Pick --option north=Go --option south=Go --link "two words" \
    > "$home/refused.out" 2> "$home/refused.err" || rc=$?
  assert_grep "link must not contain spaces" "$home/refused.err" "a link with spaces was refused for another reason"
  assert_equals 1 "$rc" "hold accepted a link with spaces"
  rc=0
  run_captain "$home" hold sample-refused-call --title "Refused sample call" --reason "captain choice" \
    --action fixture --category product-design --challenge fixture --question "$(printf 'q%.0s' $(seq 1 161))" --option north=Go --option south=Go \
    > "$home/refused.out" 2> "$home/refused.err" || rc=$?
  assert_equals 1 "$rc" "hold accepted a question over its bound"
  assert_grep "keep it within 160" "$home/refused.err" "an over-long question did not name its bound"
  run_captain "$home" hold sample-spanish-call --title "Elegir la ruta" --reason "ruta pendiente" \
    --action fixture --category product-design --challenge fixture --question "¿Qué ruta tomamos?" --option "norte=Sí, ir al norte por la cañada del cañón." \
    --option "si=Sí, cámbialo|Tarda 5 min" >/dev/null \
    || fail "a label within 40 characters but over 40 bytes was refused"
  jq -e '.call.options == [{"id":"norte","label":"Sí, ir al norte por la cañada del cañón.","detail":null},
                           {"id":"si","label":"Sí, cámbialo","detail":"Tarda 5 min"}]' \
    "$home/data/sample-spanish-call/captain-call.json" >/dev/null \
    || fail "an accented label was not split from its detail at the bar: $(cat "$home/data/sample-spanish-call/captain-call.json")"
  assert_absent "$home/data/sample-refused-call" "an invalid call left a call record behind"
  pass "hold records structured call fields that snapshots export exactly, an escaped call exports none, and invalid fields mutate nothing"
}

test_structured_call_answer_by_option_id() {
  local home show out body identity
  home=$(make_home structured-answer)
  hold_route_call "$home" sample-route-call >/dev/null || fail "could not hold the structured call"
  run_captain "$home" hold sample-free-call --title "Choose the free sample route" \
    --reason "captain free route choice pending" --repo sample --action fixture --category product-design --challenge fixture \
    --question "Which free route?" --option "east=Go east" --option "west=Go west" >/dev/null \
    || fail "could not hold the free-text call"
  hold_route_call "$home" sample-release-call >/dev/null || fail "could not hold the release call"
  hold_route_call "$home" sample-guarded-call >/dev/null || fail "could not hold the guarded call"

  printf 'sample-route-call\tnorth\tGo north\n' \
    | run_captain "$home" answers --source "synthetic deck" > "$home/answer.out" \
    || fail "an option-id answer did not close the call: $(cat "$home/answer.out")"
  show=$(tasks_in "$home" show sample-route-call --full)
  assert_contains "$show" "state: done" "the option-id answer did not close the call"
  assert_contains "$show" 'Answer: north\nAnswer as shown to the captain: Go north' \
    "the resolution did not record the answer with its shown label"
  assert_not_contains "$show" "Chosen option" "the resolution recorded a label derived from the call record"
  out=$(printf 'sample-route-call\tnorth\tGo north\n' | run_captain "$home" answers --source "synthetic deck") \
    || fail "an exact replay of an option answer was not idempotent: $out"
  assert_contains "$out" "closed: sample-route-call" "the option answer replay was not reported closed"
  body=$(tasks_in "$home" show sample-route-call --full)
  assert_equals "$show" "$body" "the option answer replay changed the durable record"

  printf 'sample-free-call\tnorth\tSomething else entirely\n' \
    | run_captain "$home" answers --source "synthetic deck" >/dev/null \
    || fail "a free-text answer stopped working on a call with options"
  show=$(tasks_in "$home" show sample-free-call --full)
  assert_contains "$show" "Answer: north" "the free-text answer lost the captain's words"
  assert_not_contains "$show" "Chosen option" "an answer that names no option of its call recorded one"

  printf 'sample-release-call\tsouth\tGo south\trelease\n' \
    | run_captain "$home" answers --source "synthetic deck" >/dev/null \
    || fail "an option-id release answer failed"
  out=$(printf 'sample-release-call\tsouth\tGo south\trelease\n' | run_captain "$home" answers --source "synthetic deck") \
    || fail "an option-id release replay was not idempotent: $out"
  show=$(tasks_in "$home" show sample-release-call --full)
  assert_contains "$show" 'Answer: south\nAnswer as shown to the captain: Go south' \
    "the released option answer did not record its shown label"
  assert_not_contains "$show" "Chosen option" "the released answer recorded a label derived from the call record"
  assert_equals 1 "$(printf '%s' "$show" | grep -o 'Resolution recorded by fm-captain-hold' | wc -l | tr -d ' ')" \
    "the release replay wrote a second resolution record"

  identity=$(run_captain "$home" open sample-guarded-call --identity) || fail "could not read the guarded call identity"
  printf 'sample-guarded-call\tsouth\tGo south\n' \
    | run_captain "$home" answers --source "synthetic deck" --expected-identity "$identity" >/dev/null \
    || fail "a guarded option-id answer failed"
  show=$(tasks_in "$home" show sample-guarded-call --full)
  assert_contains "$show" "state: done" "the guarded option-id answer did not close the call"
  assert_contains "$show" 'Answer: south\nAnswer as shown to the captain: Go south' \
    "the guarded intake did not record the answer with its shown label"
  assert_not_contains "$show" "Chosen option" "the guarded intake recorded a label derived from the call record"
  pass "an option-id answer records only the answer and its shown label, replays idempotently, and free text stays free text"
}

test_structured_call_follows_its_hold_lifecycle() {
  local home snap rc show
  home=$(make_home structured-lifecycle)
  FM_CAPTAIN_HOLD_NOW=2026-07-14T10:00:00Z hold_route_call "$home" sample-route-call >/dev/null \
    || fail "could not hold the structured call"
  FM_CAPTAIN_HOLD_NOW=2026-07-14T11:00:00Z run_captain "$home" hold sample-route-call \
    --reason "captain sample route choice still pending" --action fixture --category product-design --challenge fixture >/dev/null \
    || fail "could not repeat the active hold without call fields"
  snap=$(run_fleet_snapshot "$home") || fail "fleet snapshot failed after a repeated hold"
  printf '%s' "$snap" | jq -e --argjson want "$ROUTE_CALL" \
    '[.backlog.records[] | select(.id == "sample-route-call")][0].call == $want' >/dev/null \
    || fail "repeating an active hold without call fields dropped its call: $snap"

  printf 'sample-route-call\tlater\tNot yet\trelease\n' \
    | run_captain "$home" answers --source "synthetic deck" >/dev/null || fail "could not release the call"
  rc=0
  FM_CAPTAIN_HOLD_NOW=2026-07-14T12:00:00Z run_captain "$home" hold sample-route-call \
    --reason "captain route choice again" --action fixture --category product-design --challenge fixture > "$home/rehold.out" 2> "$home/rehold.err" || rc=$?
  assert_equals 1 "$rc" "a re-hold after a release reused the previous lifecycle's options"
  show=$(tasks_in "$home" show sample-route-call --full)
  assert_contains "$show" "held: no" "a refused re-hold still held the released work"
  FM_CAPTAIN_HOLD_NOW=2026-07-14T12:00:00Z run_captain "$home" hold sample-route-call "${FM_TEST_CALL[@]}" \
    --reason "captain route choice again" >/dev/null || fail "could not re-hold released work"
  snap=$(run_fleet_snapshot "$home") || fail "fleet snapshot failed after a re-hold"
  printf '%s' "$snap" | jq -e '[.backlog.records[] | select(.id == "sample-route-call")][0].call
    | .question == "Which way should this go?" and ([.options[].id] == ["left","right"])' \
    >/dev/null || fail "a new hold lifecycle did not show only its own options: $snap"
  pass "a call record follows its hold lifecycle: an active repeat keeps it and a new lifecycle needs its own"
}

test_hold_requires_real_choices_or_a_recorded_escape() {
  local home rc show snap
  home=$(make_home required-call)

  rc=0
  run_captain "$home" hold sample-bare-call --title "Choose the bare route" \
    --reason "captain bare route choice pending" --repo sample --action fixture --category product-design --challenge fixture > "$home/bare.out" 2> "$home/bare.err" || rc=$?
  assert_equals 1 "$rc" "hold opened a captain call with no choices"
  assert_grep "has no captain call fields" "$home/bare.err" "the refusal did not say what was missing"
  assert_grep 'hold sample-bare-call --reason' "$home/bare.err" "the refusal did not show the expected call shape"
  assert_grep '--option <id>="<choice>" --option <id>="<choice>"' "$home/bare.err" \
    "the refusal did not show two options in the expected call shape"
  assert_grep '--no-options "<why there are no choices>"' "$home/bare.err" "the refusal did not show the escape"
  assert_no_grep sample-bare-call "$home/data/backlog.md" "a refused call still created its task"
  assert_absent "$home/data/sample-bare-call" "a refused call left a call record behind"

  rc=0
  run_captain "$home" hold sample-bare-call --title "Choose the bare route" --reason "routine integration" \
    --repo sample --action fixture --question "Which route?" --option north=North --option south=South \
    > "$home/missing-category.out" 2> "$home/missing-category.err" || rc=$?
  assert_equals 1 "$rc" "hold accepted a missing category"
  assert_grep '--category is required' "$home/missing-category.err" "the missing-category refusal did not explain the requirement"
  assert_grep 'act and report' "$home/missing-category.err" "the missing category refusal omitted the instruction"
  assert_no_grep sample-bare-call "$home/data/backlog.md" "a missing category still created its task"

  rc=0
  run_captain "$home" hold sample-bare-call --title "Choose the bare route" --reason "routine integration" \
    --repo sample --action fixture --category integration --challenge fixture --question "Which route?" --option north=North --option south=South \
    > "$home/category.out" 2> "$home/category.err" || rc=$?
  assert_equals 1 "$rc" "hold accepted a category outside the closed list"
  assert_grep 'act and report' "$home/category.err" "the unsupported category refusal omitted the instruction"
  assert_no_grep sample-bare-call "$home/data/backlog.md" "an unsupported category still created its task"

  local category
  for category in product-design unbacked-destructive money credentials-security captain-only-fact requirement-reduction; do
    run_captain "$home" hold "sample-category-$category" --title "Allowed category" --reason "captain decision" \
      --repo sample --action fixture --category "$category" --challenge fixture --charge 'Sample registry plan, 10 USD' \
      --question "Which route?" --option yes=Yes --option no=No >/dev/null \
      || fail "hold rejected allowed category $category"
  done

  # The real case that reached the captain: subscription quota held as money.
  tasks_in "$home" add sample-quota-eval "Measure the sample primary" --repo sample >/dev/null \
    || fail "could not create the quota fixture"
  cp "$home/data/backlog.md" "$home/backlog.before"
  rc=0
  run_captain "$home" hold sample-quota-eval --reason "Gasta cuota de la suscripción" --action fixture --category money \
    --challenge fixture --question "¿Gasto cuota para medirlo?" --option corto="Sí, 30 min" --option no="Todavía no" \
    > "$home/quota.out" 2> "$home/quota.err" || rc=$?
  assert_equals 1 "$rc" "hold accepted quota as money"
  assert_equals 1 "$(wc -l < "$home/quota.err" | tr -d ' ')" "the quota refusal was not one line"
  assert_grep 'never held' "$home/quota.err" "the quota refusal did not say quota is never held"
  assert_grep 'pass --charge' "$home/quota.err" "the quota refusal did not say how a real charge passes"
  cmp -s "$home/backlog.before" "$home/data/backlog.md" || fail "a refused quota hold changed the backlog"

  rc=0
  run_captain "$home" hold sample-quota-eval --reason "captain must choose" --action fixture --category product-design \
    --question "Which route?" --option north=North --option south=South \
    > "$home/challenge.out" 2> "$home/challenge.err" || rc=$?
  assert_equals 1 "$rc" "hold opened a call without questioning it"
  assert_equals 1 "$(wc -l < "$home/challenge.err" | tr -d ' ')" "the challenge refusal was not one line"
  assert_grep 'is it reversible' "$home/challenge.err" "the challenge refusal did not ask the questions"
  assert_grep 'pass --challenge' "$home/challenge.err" "the challenge refusal did not say how to pass"
  cmp -s "$home/backlog.before" "$home/data/backlog.md" || fail "an unquestioned hold changed the backlog"

  run_captain "$home" hold sample-quota-eval --reason "buy the sample registry plan" --action fixture --category money \
    --charge "Sample registry plan, 10 USD" --challenge "No rule authorizes payments and the charge cannot be undone" \
    --question "Buy the plan?" --option yes=Buy --option no=Skip >/dev/null \
    || fail "hold refused a real charge with its challenge"
  show=$(tasks_in "$home" show sample-quota-eval --full)
  assert_contains "$show" 'Captain hold challenge: No rule authorizes payments' "the hold did not record its challenge"
  assert_contains "$show" 'Captain hold charge: Sample registry plan, 10 USD' "the hold did not record its charge"

  rc=0
  run_captain "$home" hold sample-bare-call --title "Choose the bare route" --reason "captain choice" \
    --repo sample --action fixture --category product-design --challenge fixture --question "Which route?" --option north=North > "$home/one.out" 2> "$home/one.err" || rc=$?
  assert_equals 1 "$rc" "hold opened a captain call with a single choice"
  assert_grep "at least two --option choices" "$home/one.err" "the one-option refusal did not name the minimum"
  assert_grep '--no-options' "$home/one.err" "the one-option refusal did not show the escape"
  assert_no_grep sample-bare-call "$home/data/backlog.md" "a one-option call still created its task"

  tasks_in "$home" add sample-work "Ship the sample work" --repo sample >/dev/null \
    || fail "could not create the work item fixture"
  cp "$home/data/backlog.md" "$home/backlog.before"
  rc=0
  run_captain "$home" hold sample-work --reason "captain must pick the sample scope" \
    > "$home/work.out" 2> "$home/work.err" || rc=$?
  assert_equals 1 "$rc" "hold put an existing work item on a captain call with no choices"
  cmp -s "$home/backlog.before" "$home/data/backlog.md" \
    || fail "a refused hold of an existing work item changed the backlog"

  for args in "--no-options" "--option north=North" "--recommended north"; do
    rc=0
    # shellcheck disable=SC2086  # Each case is a deliberately word-split flag list.
    run_captain "$home" hold sample-wait-call --title "Wait for the sample login" \
      --reason "captain login pending" --repo sample --action fixture --category credentials-security --challenge fixture --no-options "the captain must log in" $args \
      > "$home/escape.out" 2> "$home/escape.err" || rc=$?
    assert_equals 1 "$rc" "hold accepted a malformed escape: $args"
    assert_no_grep sample-wait-call "$home/data/backlog.md" "a refused escape still created its task: $args"
  done
  rc=0
  run_captain "$home" hold sample-wait-call --title "Wait for the sample login" --reason "captain login pending" \
    --repo sample --action fixture --category credentials-security --challenge fixture --no-options "" > "$home/escape.out" 2> "$home/escape.err" || rc=$?
  assert_equals 1 "$rc" "hold accepted an empty escape reason"
  assert_no_grep sample-wait-call "$home/data/backlog.md" "an empty escape reason still created its task"

  run_captain "$home" hold sample-wait-call --title "Wait for the sample login" --reason "captain login pending" \
    --repo sample --action fixture --category credentials-security --challenge fixture --no-options "the captain must log in to the sample registry" >/dev/null \
    || fail "hold refused a recorded escape for a wait with no choices"
  jq -e '.call == null and .no_options == "the captain must log in to the sample registry"' \
    "$home/data/sample-wait-call/captain-call.json" >/dev/null \
    || fail "the escape reason was not recorded: $(cat "$home/data/sample-wait-call/captain-call.json")"
  run_captain "$home" hold sample-open-call --title "Name the sample release" --reason "captain names the release" \
    --repo sample --action fixture --category product-design --challenge fixture --question "What should we call the sample release?" \
    --no-options "the captain names it in their own words" >/dev/null \
    || fail "hold refused an open question with a recorded escape"
  snap=$(run_fleet_snapshot "$home") || fail "fleet snapshot failed with escaped calls"
  printf '%s' "$snap" | jq -e '
    ([.backlog.records[] | select(.id == "sample-wait-call")][0]) as $wait
    | ([.backlog.records[] | select(.id == "sample-open-call")][0]) as $open
    | ($wait | has("call") | not) and $wait.hold_reason == "captain login pending"
      and $open.call.question == "What should we call the sample release?" and $open.call.options == []
  ' >/dev/null || fail "escaped calls were not exported as a plain wait and an open question: $snap"

  FM_CAPTAIN_HOLD_NOW=2026-07-14T11:00:00Z run_captain "$home" hold sample-wait-call \
    --reason "captain login still pending" --action fixture --category credentials-security --challenge fixture --until 2026-08-01 >/dev/null \
    || fail "a deferral of an active escaped hold needed its fields again"
  jq -e '.no_options == "the captain must log in to the sample registry"' \
    "$home/data/sample-wait-call/captain-call.json" >/dev/null \
    || fail "a deferral of an active escaped hold dropped its recorded reason"

  run_captain "$home" hold sample-legacy-call "${FM_TEST_CALL[@]}" --title "Choose the legacy route" \
    --reason "captain legacy route choice pending" --repo sample >/dev/null \
    || fail "could not hold the legacy fixture"
  rm -f "$home/data/sample-legacy-call/captain-call.json"
  rc=0
  run_captain "$home" hold sample-legacy-call --reason "captain legacy route still pending" --until 2026-08-01 \
    > "$home/legacy.out" 2> "$home/legacy.err" || rc=$?
  assert_equals 1 "$rc" "a deferral of an active hold with no card was accepted without choices"
  show=$(tasks_in "$home" show sample-legacy-call --full)
  assert_not_contains "$show" "2026-08-01" "a refused deferral still recorded its date"
  run_captain "$home" hold sample-legacy-call "${FM_TEST_CALL[@]}" --reason "captain legacy route still pending" \
    --until 2026-08-01 >/dev/null || fail "a deferral that adds the card was refused"
  jq -e '.call.options | length == 2' "$home/data/sample-legacy-call/captain-call.json" >/dev/null \
    || fail "a deferral that adds the card did not record it"

  rc=0
  run_shim "$home" hold sample-origin bare-shim --title "Choose the shim route" --reason "captain shim choice" \
    --repo sample > "$home/shim.out" 2> "$home/shim.err" || rc=$?
  assert_equals 1 "$rc" "the legacy decision shim opened a captain call with no choices"
  assert_no_grep sample-origin-decision-bare-shim "$home/data/backlog.md" "the refused shim hold still created its task"
  pass "hold refuses a captain call without real choices before any mutation, and records the escape for one with none"
}

test_independent_calls_from_one_origin_each_keep_their_card() {
  local home id json
  home=$(make_home independent-calls)
  id=sample-trip-review
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" "Review the sample trip" --kind scout --repo sample --start >/dev/null \
    || fail "could not create the review fixture"
  write_origin_meta "$home" "$id"
  printf 'done: report complete\n' > "$home/state/$id.status"
  hold_route_call "$home" sample-route-call --origin "$id" >/dev/null \
    || fail "could not hold the route call for the review"
  run_captain "$home" hold sample-budget-call --action fixture --category money --challenge fixture --charge 'Sample registry plan, 10 USD' --title "Approve the sample budget" \
    --reason "captain sample budget approval pending" --repo sample --origin "$id" \
    --question "Approve the sample budget?" --option "yes=Approve it" --option "no=Not now" >/dev/null \
    || fail "could not hold the budget call for the same review"
  run_captain "$home" complete "$id" sample-route-call sample-budget-call >/dev/null \
    || fail "complete refused two independent calls from one review"
  assert_grep "decision_keys=sample-budget-call,sample-route-call" "$home/state/$id.meta" \
    "the inventory did not record both independent calls"

  printf 'sample-route-call\tnorth\tGo north\n' \
    | run_captain "$home" answers --source "synthetic deck" >/dev/null || fail "could not answer the route call"
  run_captain "$home" verify "$id" >/dev/null || fail "answering one call broke the review's inventory"
  json=$(run_bearings "$home") || fail "bearings failed with two calls from one review"
  printf '%s' "$json" | jq -e '
    ([.decisions_open[] | select(.id == "sample-budget-call")][0].call) as $budget
    | ([.decisions_open[] | select(.id == "sample-route-call")] | length) == 0
      and $budget.question == "Approve the sample budget?"
      and ($budget.options | map(.id)) == ["yes", "no"]
  ' >/dev/null || fail "answering one call did not leave the other open with its own options: $json"
  pass "independent calls from one review each keep their own card, and answering one leaves the other open"
}

test_work_item_blocked_by_several_calls_waits_for_every_answer() {
  local home snap json
  home=$(make_home blocked-by-calls)
  tasks_in "$home" add sample-trip-work "Plan the sample trip" --repo sample >/dev/null \
    || fail "could not create the queued work item"
  hold_route_call "$home" sample-route-call >/dev/null || fail "could not hold the route call"
  run_captain "$home" hold sample-budget-call --action fixture --category money --challenge fixture --charge 'Sample registry plan, 10 USD' --title "Approve the sample budget" \
    --reason "captain sample budget approval pending" --repo sample \
    --question "Approve the sample budget?" --option "yes=Approve it" --option "no=Not now" >/dev/null \
    || fail "could not hold the budget call"
  tasks_in "$home" block sample-trip-work --by sample-route-call >/dev/null || fail "could not block the work on the route call"
  tasks_in "$home" block sample-trip-work --by sample-budget-call >/dev/null || fail "could not block the work on the budget call"

  printf 'sample-route-call\tnorth\tGo north\n' \
    | run_captain "$home" answers --source "synthetic deck" >/dev/null || fail "could not answer the route call"
  snap=$(run_fleet_snapshot "$home") || fail "fleet snapshot failed with one call still open"
  printf '%s' "$snap" | jq -e '
    [.backlog.records[] | select(.id == "sample-trip-work")][0]
    | .state == "queued" and .unresolved_blocker_ids == ["sample-budget-call"]
  ' >/dev/null || fail "answering one call unblocked work still gated by another: $snap"
  json=$(run_bearings "$home") || fail "bearings failed with one call still open"
  printf '%s' "$json" | jq -e '
    [.gates[] | select(.id == "sample-trip-work")][0].blocked_by == "sample-budget-call"
      and ([.decisions_open[] | select(.id == "sample-budget-call")] | length) == 1
  ' >/dev/null || fail "Bearings did not keep the work blocked on the open call: $json"

  printf 'sample-budget-call\tyes\tApprove it\n' \
    | run_captain "$home" answers --source "synthetic deck" >/dev/null || fail "could not answer the budget call"
  snap=$(run_fleet_snapshot "$home") || fail "fleet snapshot failed after every call was answered"
  printf '%s' "$snap" | jq -e '[.backlog.records[] | select(.id == "sample-trip-work")][0].unresolved_blocker_ids == []' \
    >/dev/null || fail "answering every call left the work blocked: $snap"
  json=$(run_bearings "$home") || fail "bearings failed after every call was answered"
  printf '%s' "$json" | jq -e '[.gates[] | select(.id == "sample-trip-work")][0].blocked_by == "-"' \
    >/dev/null || fail "Bearings still showed the work blocked after every call was answered: $json"
  pass "a work item blocked by several calls stays blocked until every call is answered"
}

test_structured_call_reaches_parent_bearings_from_a_secondmate() {
  local parent mate fakebin json
  parent=$(make_home structured-parent)
  mate="$TMP_ROOT/structured-mate-home"
  mkdir -p "$mate/data" "$mate/state" "$mate/config" "$mate/projects" "$mate/bin"
  fm_test_tasks_toml "$mate/.tasks.toml"
  printf '# Synthetic secondmate home\n' > "$mate/AGENTS.md"
  printf 'structured-mate\n' > "$mate/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$parent" > "$mate/.fm-secondmate-parent"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$mate/data/backlog.md"
  fakebin=$(fm_fakebin "$mate")
  fm_fake_exit0 "$fakebin" tmux treehouse no-mistakes gh gh-axi
  hold_route_call "$mate" sample-route-call >/dev/null || fail "secondmate hold refused call fields"
  PATH="$mate/fakebin:$PATH" FM_HOME="$mate" "$ROOT/bin/fm-home-summary-refresh.sh" \
    || fail "the secondmate could not publish its home summary"
  jq -e --argjson want "$ROUTE_CALL" \
    '[.decisions_open[] | select(.id == "sample-route-call")][0].call == $want
     and [.queued[] | select(.id == "sample-route-call")][0].call == $want' \
    "$mate/state/home-summary.json" >/dev/null \
    || fail "the secondmate summary did not carry the call: $(cat "$mate/state/home-summary.json")"
  printf -- '- structured-mate - synthetic scope (home: %s; scope: sample reviews; projects: sample; added 2026-07-14)\n' \
    "$mate" > "$parent/data/secondmates.md"
  fm_write_secondmate_meta "$parent/state/structured-mate.meta" "$mate" "firstmate:fm-structured-mate" sample
  json=$(run_bearings "$parent") || fail "parent Bearings failed with a secondmate call"
  printf '%s' "$json" | jq -e --argjson want "$ROUTE_CALL" '
    [.decisions_open[] | select(.owner == "structured-mate" and (.id | endswith("sample-route-call")))][0].call == $want
  ' >/dev/null || fail "a secondmate call did not reach the parent Captain's Call row: $json"

  jq '(.decisions_open[] | select(.id == "sample-route-call") | .call) |= (.options = {"id":"north"} | .recommended = ["north"])' \
    "$mate/state/home-summary.json" > "$mate/state/home-summary.json.tmp" \
    && mv "$mate/state/home-summary.json.tmp" "$mate/state/home-summary.json"
  json=$(run_bearings "$parent") || fail "parent Bearings failed on a malformed secondmate call"
  printf '%s' "$json" | jq -e '
    [.decisions_open[] | select(.owner == "structured-mate" and (.id | endswith("sample-route-call")))][0].call
    | .question == "Which sample route do we take?" and .options == [] and .recommended == null
  ' >/dev/null || fail "a malformed secondmate call was not re-bounded to an empty choice list: $json"
  pass "a secondmate's structured call reaches the parent Captain's Call row, and a malformed one cannot break Bearings"
}

intake_snapshot() {  # <home>
  find "$1/data" "$1/state" -type f -exec cksum {} \; | LC_ALL=C sort
}

expect_intake_refusal() {  # <home> <exit> <error> <reason-or-empty> <command...>
  local home=$1 expected_rc=$2 error=$3 reason=$4 before after rc=0
  shift 4
  before=$(intake_snapshot "$home")
  run_captain "$home" "$@" > "$home/refused.out" 2> "$home/refused.err" || rc=$?
  assert_equals "$expected_rc" "$rc" "guarded intake returned the wrong refusal status"
  jq -e --arg error "$error" --arg reason "$reason" \
    '.error == $error and (if $reason == "" then true else .reason == $reason end)' \
    "$home/refused.err" >/dev/null || fail "guarded intake did not expose its stable error: $(cat "$home/refused.err")"
  after=$(intake_snapshot "$home")
  assert_equals "$before" "$after" "refused intake changed backlog/body/archive/request/queue state"
}

# shellcheck disable=SC2016  # Literal shell syntax in answers must survive.
test_expected_identity_intakes() {
  local home identity current show capabilities before key mode
  home=$(make_home identity-intakes)
  capabilities=$(run_captain "$home" capabilities --json) || fail "capabilities failed"
  printf '%s' "$capabilities" | jq -e '
    .schema == "fm-captain-hold.capabilities.v1" and .guarded_input == "single-row"
    and .expected_identity == ["answer", "answers", "reconcile-requests", "complete-action", "correct"]
    and .attachments == true and .correction == true
  ' >/dev/null || fail "capabilities did not advertise the atomic intake contract"
  [ ! -e "$home/state/reconcile-requests" ] || fail "capabilities created request state"
  printf 'Keep café, $(literal), and an exact second line.\nSecond line.\n' > "$home/decision.txt"
  FM_CAPTAIN_HOLD_NOW=2026-06-01T12:00:00Z run_captain "$home" hold cas-work "${FM_TEST_CALL[@]}" \
    --title "Choose work" --reason "choose" >/dev/null || fail "cannot seed guarded work"
  identity=$(run_captain "$home" open cas-work --identity) || fail "cannot read guarded identity"
  assert_equals '2026-06-01T12:00:00Z#0' "$identity" "open returned an unexpected lifecycle identity"
  run_captain "$home" answer cas-work --decision-file "$home/decision.txt" --release \
    --expected-identity "$identity" >/dev/null || fail "equal identity rejected the direct freeform answer"
  show=$(tasks_in "$home" show cas-work --full)
  assert_contains "$show" 'Resolution mode: released' "guarded release did not record its mode"
  assert_contains "$show" 'Keep café, $(literal), and an exact second line.' "guarded freeform lost the answer"
  expect_intake_refusal "$home" 3 identity-conflict not-open answer cas-work \
    --decision-file "$home/decision.txt" --release --expected-identity "$identity"

  # Re-hold at the SAME timestamp deliberately: the canonical answer count,
  # rather than the clock alone, must distinguish the two lifecycles.
  FM_CAPTAIN_HOLD_NOW=2026-06-01T12:00:00Z run_captain "$home" hold cas-work "${FM_TEST_CALL[@]}" \
    --reason "choose again" >/dev/null || fail "cannot re-hold guarded work"
  current=$(run_captain "$home" open cas-work --identity) || fail "cannot read re-held identity"
  assert_equals '2026-06-01T12:00:00Z#1' "$current" "release/re-hold lost the lifecycle count"
  run_captain "$home" bind cas-board >/dev/null || fail "cannot bind guarded reconcile source"
  printf 'cas-work\tcheck this again\n' | run_captain "$home" reconcile-requests \
    --source-id cas-board --source board --expected-identity "$current" >/dev/null \
    || fail "equal identity rejected a reconcile request"
  show=$(tasks_in "$home" show cas-work --full)
  assert_contains "$show" 'hold_kind: captain' "guarded reconcile released the call"
  assert_contains "$show" 'state: queued' "guarded reconcile closed the call"
  assert_equals "$current" "$(run_captain "$home" open cas-work --identity)" \
    "guarded reconcile recorded an answer"
  before=$(intake_snapshot "$home")
  printf 'cas-work\tcheck this again\n' | run_captain "$home" reconcile-requests \
    --source-id cas-board --source board --expected-identity "$current" >/dev/null \
    || fail "pending guarded reconcile retry failed"
  assert_equals "$before" "$(intake_snapshot "$home")" "pending reconcile retry duplicated durable state"
  for mode in 'done' release; do
    printf 'cas-work\tKeep this exact freeform answer; café\tLabel\t%s\n' "$mode" \
      | expect_intake_refusal "$home" 3 identity-conflict mismatch answers --source board --expected-identity "$identity"
  done
  expect_intake_refusal "$home" 3 identity-conflict mismatch answer cas-work \
    --decision-file "$home/decision.txt" --expected-identity "$identity"
  printf 'cas-work\trecheck changed call\n' | expect_intake_refusal "$home" 3 identity-conflict mismatch \
    reconcile-requests --source-id cas-board --source board --expected-identity "$identity"

  # A valid first row followed by another row (even an invalid one) cannot
  # partially apply. Empty and malformed guarded selections also fail closed.
  for key in cas-work invalid/key; do
    printf 'cas-work\tgo\t\n%s\tgo\t\n' "$key" \
      | expect_intake_refusal "$home" 2 invalid-guarded-input '' answers --source board --expected-identity "$current"
    printf 'cas-work\n%s\n' "$key" | expect_intake_refusal "$home" 2 invalid-guarded-input '' \
      reconcile-requests --source-id cas-board --source board --expected-identity "$current"
  done
  printf '' | expect_intake_refusal "$home" 2 invalid-guarded-input '' answers --source board --expected-identity "$current"
  printf 'cas-work\tgo\tlabel\tdone\textra\n' \
    | expect_intake_refusal "$home" 2 invalid-guarded-input '' answers --source board --expected-identity "$current"
  printf 'cas-work\treconcile\t\trelease\n' \
    | expect_intake_refusal "$home" 2 invalid-guarded-input '' answers --source board --expected-identity "$current"
  printf 'cas-work\tnote\textra\n' | expect_intake_refusal "$home" 2 invalid-guarded-input '' \
    reconcile-requests --source-id cas-board --source board --expected-identity "$current"
  expect_intake_refusal "$home" 3 identity-conflict absent answer absent-call \
    --decision-file "$home/decision.txt" --expected-identity "$current"
  printf 'absent-call\tgo\t\n' | expect_intake_refusal "$home" 3 identity-conflict absent \
    answers --source board --expected-identity "$current"
  printf 'absent-call\n' | expect_intake_refusal "$home" 3 identity-conflict absent \
    reconcile-requests --source-id cas-board --source board --expected-identity "$current"

  printf 'cas-work\tShip with café and $(literal); keep words.\tCustom freeform\tdone\n' \
    | run_captain "$home" answers --source board --expected-identity "$current" >/dev/null \
    || fail "equal identity rejected a keyed freeform answer"
  show=$(tasks_in "$home" show cas-work --full)
  assert_contains "$show" 'state: done' "guarded keyed answer did not close its call"
  assert_contains "$show" 'Ship with café and $(literal); keep words.' "guarded keyed answer changed freeform text"
  assert_absent "$home/state/reconcile-requests/cas-work.request" "guarded answer did not retire its reconcile request"
  printf 'cas-work\tShip with café and $(literal); keep words.\tCustom freeform\tdone\n' \
    | expect_intake_refusal "$home" 3 identity-conflict not-open answers --source board --expected-identity "$current"
  printf 'cas-work\n' | expect_intake_refusal "$home" 3 identity-conflict not-open \
    reconcile-requests --source-id cas-board --source board --expected-identity "$current"
  # The exact unguarded keyed replay still succeeds as before.
  printf 'cas-work\tShip with café and $(literal); keep words.\tCustom freeform\tdone\n' \
    | run_captain "$home" answers --source board >/dev/null || fail "legacy exact replay changed"
  pass "atomic identity guards accept current calls and refuse stale/replayed/batched intakes without durable effects"
}

test_expected_identity_secondmate() {
  local parent mate channel identity before
  parent=$(make_home cas-parent)
  mate=$(make_home cas-mate)
  printf 'cas-mate\n' > "$mate/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$parent" > "$mate/.fm-secondmate-parent"
  channel="$parent/state/cas-mate.status"
  run_captain "$mate" hold cas-mate-call "${FM_TEST_CALL[@]}" --title "Mate choice" --reason choose >/dev/null \
    || fail "cannot seed mate identity call"
  identity=$(run_captain "$mate" open cas-mate-call --identity) || fail "cannot read mate identity"
  before=$(cat "$channel")
  printf 'cas-mate-call\tgo\t\n' | expect_intake_refusal "$mate" 3 identity-conflict mismatch \
    answers --source board --expected-identity 'stale#0'
  assert_equals "$before" "$(cat "$channel")" "identity refusal published a parent resolution"
  run_captain "$mate" bind mate-board >/dev/null || fail "cannot bind mate board"
  printf 'cas-mate-call\n' | expect_intake_refusal "$mate" 3 identity-conflict mismatch \
    reconcile-requests --source-id mate-board --source board --expected-identity 'stale#0'
  assert_equals "$before" "$(cat "$channel")" "reconcile refusal changed parent state"
  printf 'cas-mate-call\n' | run_captain "$mate" reconcile-requests --source-id mate-board \
    --source board --expected-identity "$identity" >/dev/null || fail "mate guarded reconcile failed"
  assert_equals "$before" "$(cat "$channel")" "reconcile answered the parent decision"
  printf 'cas-mate-call\tgo\t\trelease\n' | run_captain "$mate" answers --source board \
    --expected-identity "$identity" >/dev/null || fail "mate guarded release failed"
  assert_grep 'resolved [key=captain-hold-cas-mate-call-1]' "$channel" "mate guarded answer did not resolve its parent key"
  before=$(cat "$channel")
  printf 'cas-mate-call\tgo\t\trelease\n' | expect_intake_refusal "$mate" 3 identity-conflict not-open \
    answers --source board --expected-identity "$identity"
  assert_equals "$before" "$(cat "$channel")" "mate guarded replay republished the parent decision"
  pass "secondmate guarded answers route only accepted transitions to the parent"
}

test_expected_identity_waits_for_control_lock() {
  local home identity real_sleep
  home=$(make_home cas-lock)
  FM_CAPTAIN_HOLD_NOW=2026-06-01T12:00:00Z run_captain "$home" hold cas-locked "${FM_TEST_CALL[@]}" \
    --title "Lock choice" --reason choose >/dev/null || fail "cannot seed lock call"
  identity=$(run_captain "$home" open cas-locked --identity) || fail "cannot read lock identity"
  printf 'Close the old call.\n' > "$home/decision.txt"
  real_sleep=$(command -v sleep)
  cat > "$home/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
if [ "${FM_TEST_CAS_TRACK:-}" = 1 ] && [ "${1:-}" = show ]; then
  : > "$FM_HOME/first-read"
fi
exec "$REAL_TASKS_AXI" "$@"
SH
  cat > "$home/fakebin/sleep" <<'SH'
#!/usr/bin/env bash
if [ "${FM_TEST_CAS_TRACK:-}" = 1 ] && [ "${1:-}" = 0.1 ]; then
  : > "$FM_HOME/waiting-for-control"
fi
exec "$FM_TEST_CAS_SLEEP" "$@"
SH
  chmod +x "$home/fakebin/tasks-axi" "$home/fakebin/sleep"
  (
    export FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data"
    # shellcheck source=bin/fm-wake-lib.sh
    . "$ROOT/bin/fm-wake-lib.sh"
    local lock="$home/state/.control-cas-locked.lock" pid rc=0
    fm_lock_acquire_wait "$lock" || fail "cannot acquire fixture task control"
    # shellcheck disable=SC2031 # The fixture inherits its identity from the parent shell.
    FM_TEST_CAS_TRACK=1 FM_TEST_CAS_SLEEP="$real_sleep" run_captain "$home" answer cas-locked --decision-file "$home/decision.txt" \
      --expected-identity "$identity" > "$home/lock.out" 2> "$home/lock.err" &
    pid=$!
    wait_for_test_file "$home/waiting-for-control" "$pid" \
      || { fm_lock_release "$lock"; wait "$pid"; fail "intake never reached the contested task control lock"; }
    if [ -e "$home/first-read" ]; then
      fm_lock_release "$lock"
      wait "$pid"
      fail "intake read the lifecycle before acquiring task control"
    fi
    # This fixture holds the SAME production lock while another lifecycle
    # becomes canonical; the waiting intake must observe it after handoff.
    tasks_in "$home" update cas-locked --body 'Captain hold set: 2026-06-02T12:00:00Z' >/dev/null \
      || { fm_lock_release "$lock"; wait "$pid"; fail "cannot change fixture lifecycle under control"; }
    fm_lock_release "$lock" || fail "cannot release fixture task control"
    wait "$pid" || rc=$?
    assert_equals 3 "$rc" "intake did not compare the lifecycle after acquiring control"
    jq -e '.error == "identity-conflict" and .reason == "mismatch"' "$home/lock.err" >/dev/null \
      || fail "lock handoff did not return an identity conflict"
    # The holder's temporary lock records are deliberately excluded here.
    assert_equals '2026-06-02T12:00:00Z#0' "$(run_captain "$home" open cas-locked --identity)" \
      "waiting intake changed the newer lifecycle"
    assert_absent "$home/state/.wake-queue" "waiting stale intake queued a wake"
  ) || fail "atomic task control handoff failed"
  pass "identity comparison observes canonical state under the transition's task control lock"
}

test_expected_identity_backend_failures() {
  local home identity mode intake before rc expected_rc capabilities
  home=$(make_home cas-read-errors)
  run_captain "$home" hold cas-read "${FM_TEST_CALL[@]}" --title "Read choice" --reason choose >/dev/null \
    || fail "cannot seed backend read fixture"
  identity=$(run_captain "$home" open cas-read --identity) || fail "cannot read backend fixture identity"
  run_captain "$home" bind read-board >/dev/null || fail "cannot bind backend read fixture"
  printf 'Read failure must never answer.\n' > "$home/decision.txt"
  cat > "$home/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_CAS_CALL_LOG"
if [ "${1:-}" = show ] && [ "${2:-}" = cas-read ]; then
  case "${FM_TEST_CAS_READ:-}" in
    failure) printf 'code: UNAVAILABLE\nerror: synthetic unreadable canonical task\n'; exit 1 ;;
    timeout) sleep 10; exit 124 ;;
  esac
fi
exec "$REAL_TASKS_AXI" "$@"
SH
  chmod +x "$home/fakebin/tasks-axi"
  # Discovery must work without creating a home or invoking the backend at all.
  capabilities=$(FM_HOME="$home/absent-home" FM_STATE_OVERRIDE="$home/absent-home/state" \
    FM_DATA_OVERRIDE="$home/absent-home/data" FM_TEST_CAS_CALL_LOG="$home/backend.calls" \
    PATH="$home/fakebin:$PATH" bash "$ROOT/bin/fm-captain-hold.sh" capabilities --json) \
    || fail "capabilities requires a configured home or backend"
  printf '%s' "$capabilities" | jq -e '.expected_identity | index("answers") != null' >/dev/null \
    || fail "discovery omitted guarded answers"
  assert_absent "$home/absent-home" "capabilities created home/state directories"
  assert_absent "$home/backend.calls" "capabilities invoked tasks-axi"
  for mode in failure timeout; do
    expected_rc=2
    [ "$mode" != timeout ] || expected_rc=124
    for intake in answer answers reconcile-requests; do
      before=$(intake_snapshot "$home")
      rc=0
      case "$intake" in
        answer)
          FM_TEST_CAS_READ="$mode" FM_TEST_CAS_CALL_LOG="$home/backend.calls" FM_BACKLOG_ROW_TIMEOUT_SECS=1 \
            run_captain "$home" answer cas-read --decision-file "$home/decision.txt" \
              --expected-identity "$identity" > "$home/backend.out" 2> "$home/backend.err" || rc=$?
          ;;
        answers)
          printf 'cas-read\tgo\t\n' | FM_TEST_CAS_READ="$mode" FM_TEST_CAS_CALL_LOG="$home/backend.calls" \
            FM_BACKLOG_ROW_TIMEOUT_SECS=1 run_captain "$home" answers --source board \
              --expected-identity "$identity" > "$home/backend.out" 2> "$home/backend.err" || rc=$?
          ;;
        reconcile-requests)
          printf 'cas-read\n' | FM_TEST_CAS_READ="$mode" FM_TEST_CAS_CALL_LOG="$home/backend.calls" \
            FM_BACKLOG_ROW_TIMEOUT_SECS=1 run_captain "$home" reconcile-requests --source-id read-board \
              --source board --expected-identity "$identity" > "$home/backend.out" 2> "$home/backend.err" || rc=$?
          ;;
      esac
      assert_equals "$expected_rc" "$rc" "$intake changed backend $mode into a conflict/absence/success"
      assert_equals "$before" "$(intake_snapshot "$home")" "$intake mutated durable state after backend $mode"
      assert_no_grep identity-conflict "$home/backend.err" "$intake mislabeled backend $mode as a stale call"
      if [ "$mode" = timeout ]; then
        assert_grep 'read bound' "$home/backend.err" "$intake hid the backend read timeout"
      fi
    done
  done
  pass "capabilities is read-only and guarded backend failures/timeouts retain their status without mutation"
}

test_expected_identity_corrections() {
  local home mode identity current show
  home=$(make_home identity-corrections)
  printf 'Original answer\n' > "$home/answer"
  printf 'Corrected answer\n' > "$home/correction"
  for mode in 'done' release; do
    FM_CAPTAIN_HOLD_NOW=2026-11-08T12:00:00Z run_captain "$home" hold "cas-$mode" \
      --title Question --reason choose --action fixture --category captain-only-fact --challenge fixture --no-options 'Free response' >/dev/null || fail 'cannot seed correction'
    identity=$(run_captain "$home" open "cas-$mode" --identity)
    if [ "$mode" = release ]; then
      tasks_in "$home" start "cas-$mode" >/dev/null
      run_captain "$home" answer "cas-$mode" --decision-file "$home/answer" --release >/dev/null || fail 'release failed'
    else
      run_captain "$home" answer "cas-$mode" --decision-file "$home/answer" >/dev/null || fail 'answer failed'
    fi
    current='#1'
    expect_intake_refusal "$home" 3 identity-conflict mismatch correct "cas-$mode" \
      --decision-file "$home/correction" --expected-identity "$identity"
    expect_intake_refusal "$home" 3 identity-conflict not-open answer "cas-$mode" \
      --decision-file "$home/correction" --expected-identity "$current"
    run_captain "$home" correct "cas-$mode" --decision-file "$home/correction" --expected-identity "$current" >/dev/null \
      || fail 'current closed/released identity rejected correction'
    show=$(tasks_in "$home" show "cas-$mode" --full)
    if [ "$mode" = release ]; then
      assert_contains "$show" 'state: in_flight' 'correction changed released work state'
      assert_not_contains "$show" 'hold_kind: captain' 'correction re-held released work'
    else
      assert_contains "$show" 'state: done' 'correction reopened closed work'
    fi
    assert_contains "$show" 'Corrected answer' 'correction was not recorded'
    assert_contains "$show" 'Original answer' 'correction lost the original answer'
    expect_intake_refusal "$home" 3 identity-conflict mismatch correct "cas-$mode" \
      --decision-file "$home/correction" --expected-identity "$current"
    if [ "$mode" = release ]; then
      run_captain "$home" hold "cas-$mode" --reason 'choose again' --action fixture --category captain-only-fact --challenge fixture --no-options 'Free response' >/dev/null
      current=$(run_captain "$home" open "cas-$mode" --identity)
      if run_captain "$home" correct "cas-$mode" --decision-file "$home/correction" --expected-identity "$current" \
        > /dev/null 2> "$home/reheld.err"; then fail 'correction answered a re-held question'; fi
      assert_contains "$(cat "$home/reheld.err")" 'answer the current open question' 'wrong re-held correction refusal'
    fi
  done
  expect_intake_refusal "$home" 3 identity-conflict absent correct absent-call \
    --decision-file "$home/correction" --expected-identity "$current"
  pass 'guarded corrections compare closed/released identities without reopening work or weakening answer guards'
}

test_free_answer_attachments_and_correction() {
  local home snapshot saved before
  home=$(make_home free-answer-attachments)
  printf '%s\n' '- sample [local-only] - Sample' > "$home/data/projects.md"
  tasks_in "$home" add origin-work 'Origin work' --repo sample >/dev/null
  run_captain "$home" hold free-call --title Question --reason choose --repo sample --origin origin-work \
    --action fixture --category captain-only-fact --challenge fixture --no-options 'Free response' >/dev/null || fail 'could not hold free response'
  printf 'Primera línea\n\nSegunda línea\n' > "$home/answer"
  printf 'image-one' > "$home/image.png"
  run_captain "$home" answer free-call --decision-file "$home/answer" --attach "$home/image.png" >/dev/null || fail 'free answer failed'
  snapshot=$(FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" work snapshot)
  saved=$(printf '%s' "$snapshot" | python3 -c 'import json,sys
v=json.load(sys.stdin); a=next(t for t in v["tasks"] if t["key"]=="task:origin-work")["recorded_answers"][0]
assert a["text"]=="Primera línea\n\nSegunda línea", a
assert a["attachments"][0]["name"]=="image.png", a
print(a["attachments"][0]["path"])') || fail 'origin cannot read complete text and attachments'
  assert_equals image-one "$(cat "$saved")" 'attachment content changed'
  before=$(cat "$home/data/backlog.md")
  run_captain "$home" answer free-call --decision-file "$home/answer" --attach "$home/image.png" >/dev/null || fail 'attachment replay failed'
  assert_equals "$before" "$(cat "$home/data/backlog.md")" 'attachment replay changed the saved answer'
  printf 'image-two' > "$home/image.png"
  : > "$home/answer"
  run_captain "$home" correct free-call --decision-file "$home/answer" --attach "$home/image.png" \
    --expected-identity '#1' >/dev/null || fail 'guarded attachment-only correction failed'
  assert_equals image-one "$(cat "$saved")" 'correction overwrote the original attachment'
  snapshot=$(FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" work snapshot)
  printf '%s' "$snapshot" | python3 -c 'import json,pathlib,sys
v=json.load(sys.stdin); rows={t["key"]:t for t in v["tasks"]}; a=rows["task:origin-work"]["recorded_answers"][0]
assert rows["task:free-call"]["backlog_state"]=="done" and a["correction"] and a["occurrence"]==2, a
assert a["application"]["state"]=="pending" and pathlib.Path(a["attachments"][0]["path"]).read_text()=="image-two", a' || fail 'correction lost delivery or reopened work'
  assert_contains "$(cat "$home/data/backlog.md")" 'Primera línea' 'correction lost original answer'
  pass 'free answers retain text, files and corrections without undoing work'
}

test_saved_answer_waits_for_application_without_reasking() {
  local home before out snapshot note before_call
  home=$(make_home saved-answer-application)
  printf '%s\n' '- sample [local-only] - Sample' > "$home/data/projects.md"
  tasks_in "$home" add origin-work "Apply the chosen exception" --repo sample >/dev/null
  cat > "$home/data/work-structure.json" <<'JSON'
{"schema":"fm-work-structure.v1","groups":{},"membership":{},"order":[],"edge_meta":{},"freeze":{"reason":"Preserve inherited freeze","except":[]}}
JSON
  before=$(cat "$home/data/work-structure.json")
  run_captain "$home" hold saved-call --title "Allow only this exception" --reason "choose exception" --repo sample --origin origin-work --action fixture --category captain-only-fact --challenge fixture \
    --question 'Allow only this exception?' --option 'allow=Allow exception' --option 'keep=Keep freeze' >/dev/null || fail 'could not hold saved-answer fixture'
  before_call=$(cat "$home/data/saved-call/captain-call.json")
  printf 'saved-call\tallow\tAllow exception\n' | run_captain "$home" answers --source kanban >/dev/null || fail 'could not record kanban answer'
  snapshot=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    bash "$ROOT/bin/fm-tasks-axi.sh" work snapshot) || fail 'saved-answer work snapshot failed'
  note=$(printf '%s' "$snapshot" | python3 -c 'import json,sys
v=json.load(sys.stdin); rows={r["key"]:r for r in v["tasks"]}; call=rows["task:saved-call"]; origin=rows["task:origin-work"]
assert call["backlog_state"]=="done" and call["question"]["open"] is False
a=call["question"]["answer"]; assert a["recorded"] and a["value"]=="allow" and a["origin"]=="origin-work", a
assert a["application"]["state"]=="pending" and a["application"]["reply"] is None, a
assert origin["recorded_answers"]==[a] and origin["pause"]["inherited"], origin
print(a["application"]["note_id"])') || fail 'saved answer became an unanswered question or an applied policy'
  [ -n "$note" ] || fail 'answer has no separate application note'
  assert_contains "$(cat "$home/state/.wake-queue")" 'captain-answer:saved-call:1' 'answer was not durably queued while handling waits'
  assert_equals "$before_call" "$(cat "$home/data/saved-call/captain-call.json")" 'answer changed the original question'
  before_call=$(cat "$home/data/backlog.md")
  printf 'saved-call\tallow\tAllow exception\n' | run_captain "$home" answers --source kanban >/dev/null || fail 'exact saved answer replay failed'
  assert_equals "$before_call" "$(cat "$home/data/backlog.md")" 'answer replay rewrote the question or answer'
  assert_equals 1 "$(find "$home/state/inbox" -maxdepth 1 -name '*.note' | wc -l | tr -d ' ')" 'answer replay duplicated its application note'
  assert_equals 1 "$(grep -c 'captain-answer:saved-call:1' "$home/state/.wake-queue")" 'answer replay duplicated its pending wake'
  if run_captain "$home" hold saved-call --reason choose --question choose --option 'a=A' --option 'b=B' >/dev/null 2>&1; then
    fail 'settled answered question was reopened'
  fi
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash "$ROOT/bin/fm-inbox.sh" reply "$note" 'Answer received; policy application remains pending review.' >/dev/null || fail 'could not publish application handling reply'
  snapshot=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    bash "$ROOT/bin/fm-tasks-axi.sh" work snapshot) || fail 'answered application snapshot failed'
  printf '%s' "$snapshot" | python3 -c 'import json,sys
v=json.load(sys.stdin); call=next(t for t in v["tasks"] if t["key"]=="task:saved-call")
assert not call["question"]["open"] and call["question"]["answer"]["value"]=="allow"
a=call["question"]["answer"]["application"]; assert a["state"]=="responded" and "pending review" in a["reply"]["body"], a' \
    || fail 'application reply lost the saved answer or claimed policy execution'
  assert_equals "$before" "$(cat "$home/data/work-structure.json")" 'answer delivery changed the inherited freeze'
  python3 - "$ROOT/bin" "$home" <<'PY' || fail 'answer projection reused an older resolution'
import pathlib, sys
sys.path.insert(0, sys.argv[1])
from fm_delivery import read_captain_answer
home = pathlib.Path(sys.argv[2])
old = 'Resolution recorded by fm-captain-hold.\nDecision digest: ' + 'a'*64 + '\nResolution mode: answered\n\nCaptain decision:\nAnswer: allow\n'
new = 'Resolution recorded by fm-captain-hold.\nDecision digest: ' + 'b'*64 + '\nResolution mode: reconciled\n\nReconciliation evidence:\nNo longer applicable.\n\n'
row = dict(id='saved-call', state='done', body=new + old)
assert read_captain_answer(home, row) is None, 'new reconciliation exposed an older answer'
row.update(state='queued', hold=dict(kind='captain'), body=old)
assert read_captain_answer(home, row) is None, 're-held call exposed an older answer'
PY
  pass 'saved kanban answer stays settled with separate pending application, origin correlation and idempotent replay'
}

test_approval_capability() {
  local home
  home=$(make_home approval-capability)
  run_captain "$home" capabilities --json | jq -e '.call_kinds == ["question","action","approval"] and .action == {where:["chat"],completion:"complete-action",persistent:true}' >/dev/null \
    || fail 'approval capability is not explicit'
  pass 'explicit approval capability preserves question/action support'
}

test_explicit_action_persists_until_authoritative_completion() {
  local home before call identity snapshot out note verb extra
  home=$(make_home explicit-action)
  printf '%s\n' '- sample [local-only] - Sample' > "$home/data/projects.md"
  tasks_in "$home" add real-work 'Work remains distinct' --kind ship --repo sample >/dev/null
  before=$(cat "$home/data/backlog.md")
  for extra in question options until; do
    case "$extra" in
      question) set -- --question 'Choose?' ;;
      options) set -- --option 'yes=Yes' ;;
      until) set -- --until 2026-12-01 ;;
    esac
    if run_captain "$home" hold invalid-action --title 'Invalid action' --reason 'Pending action' --repo sample --action fixture --category captain-only-fact --challenge fixture \
      --call-kind action --instruction 'Act in chat' --where chat "$@" >/dev/null 2>&1; then fail 'invalid action shape was accepted'; fi
    assert_equals "$before" "$(cat "$home/data/backlog.md")" 'invalid action mutated the backlog'
  done
  if run_captain "$home" hold real-work --reason 'Pending action' --action fixture --category captain-only-fact --challenge fixture --call-kind action --instruction 'Act in chat' --where chat >/dev/null 2>&1; then
    fail 'an action replaced the actual work card'
  fi
  assert_equals "$before" "$(cat "$home/data/backlog.md")" 'refused work conversion mutated work'
  run_captain "$home" hold action-call --title 'Action required' --reason 'Chat action pending' --repo sample --origin real-work --action fixture --category captain-only-fact --challenge fixture \
    --call-kind action --instruction 'Record the requested instruction in the Firstmate chat.' --where chat \
    --context 'Keep the existing policy unchanged until review.' --link data/real-work/report.md >/dev/null || fail 'action hold failed'
  tasks_in "$home" block real-work --by action-call >/dev/null
  call=$(cat "$home/data/action-call/captain-call.json")
  identity=$(run_captain "$home" open action-call --identity) || fail 'action was not an open call'
  test_approval_capability
  snapshot=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    bash "$ROOT/bin/fm-tasks-axi.sh" work snapshot) || fail 'action work snapshot failed'
  printf '%s' "$snapshot" | jq -e '
    (.tasks[] | select(.key == "task:action-call")) as $a
    | (.tasks[] | select(.key == "task:real-work")) as $w
    | $a.question.open and $a.question.call.kind == "action" and $a.question.call.where == "chat"
      and $a.question.call.instruction == "Record the requested instruction in the Firstmate chat."
      and $a.question.call.question == null and $a.question.call.options == [] and $a.question.call.recommended == null
      and $a.question.origin_task == "task:real-work" and $w.blocked_by[0].ref == "task:action-call"
  ' >/dev/null || fail 'action projection lost instruction, location or dependency/origin links'
  snapshot=$(run_fleet_snapshot "$home") || fail 'action fleet snapshot failed'
  printf '%s' "$snapshot" | jq -e '.backlog.records[] | select(.id == "action-call") | .call.kind == "action" and .call.options == []' >/dev/null \
    || fail 'shared fleet snapshot lost the explicit action facet'
  snapshot=$(run_bearings "$home") || fail 'action bearings projection failed'
  printf '%s' "$snapshot" | jq -e '.decisions_open[] | select(.id == "action-call") | .call.kind == "action" and .call.where == "chat" and .call.options == []' >/dev/null \
    || fail 'bearings stripped or converted the explicit action facet'
  before=$(cat "$home/data/backlog.md")
  run_captain "$home" hold action-call --reason 'Chat action pending' --action fixture --category captain-only-fact --challenge fixture >/dev/null || fail 'action repeat could not keep the existing call'
  assert_equals "$call" "$(cat "$home/data/action-call/captain-call.json")" 'repeat changed the action record'
  printf 'The chat was opened, but the requested action has not occurred.\n' > "$home/evidence.txt"
  if run_captain "$home" answer action-call --decision-file "$home/evidence.txt" >/dev/null 2>&1; then fail 'normal answer dismissed action'; fi
  if printf 'action-call\tdone\tOpened chat\n' | run_captain "$home" answers --source kanban >/dev/null 2>&1; then fail 'keyed answer dismissed action'; fi
  if run_captain "$home" reconcile close action-call --evidence-file "$home/evidence.txt" >/dev/null 2>&1; then fail 'reconcile dismissed action'; fi
  for verb in 'done' close unhold; do
    if FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" bash "$ROOT/bin/fm-tasks-axi.sh" "$verb" action-call >/dev/null 2>&1; then fail 'generic writer dismissed action'; fi
  done
  if run_captain "$home" hold action-call "${FM_TEST_CALL[@]}" --reason 'Make it a question' >/dev/null 2>&1; then fail 'outstanding action became a question'; fi
  if run_captain "$home" hold action-call --reason 'Expire it' --action fixture --category captain-only-fact --challenge fixture --until 2026-12-01 >/dev/null 2>&1; then fail 'action gained a time expiry'; fi
  note=$(FM_HOME="$home" bash "$ROOT/bin/fm-inbox.sh" note --json 'Opened the chat; action still pending.' | jq -r .id) || fail 'could not save ACK-only note'
  FM_HOME="$home" bash "$ROOT/bin/fm-inbox.sh" reply "$note" 'Read only; action remains pending.' >/dev/null || fail 'ACK-only reply failed'
  FM_HOME="$home" bash "$ROOT/bin/fm-inbox.sh" drain --ack "$note" >/dev/null || fail 'ACK-only note failed'
  run_captain "$home" action-pending action-call || fail 'read/ACK/opening chat completed the action'
  assert_equals "$before" "$(cat "$home/data/backlog.md")" 'read/ACK/dismissal changed the pending action or actual work'
  printf 'The requested chat instruction was actually received and recorded by the owning primary. Evidence: this controlled test receipt.\n' > "$home/completed.txt"
  if run_captain "$home" complete-action action-call --evidence-file "$home/completed.txt" --expected-identity foreign >/dev/null 2>&1; then fail 'stale action completion was accepted'; fi
  assert_equals "$before" "$(cat "$home/data/backlog.md")" 'stale action completion mutated work'
  run_captain "$home" complete-action action-call --evidence-file "$home/completed.txt" --expected-identity "$identity" >/dev/null || fail 'authoritative action completion failed'
  out=$(tasks_in "$home" show action-call --full)
  assert_contains "$out" 'state: done' 'completed action stayed open'
  assert_contains "$out" 'Resolution mode: action-completed' 'action completion became a question answer'
  assert_contains "$out" 'Action completion evidence:' 'completion lost its authoritative evidence'
  before=$(cat "$home/data/backlog.md")
  run_captain "$home" complete-action action-call --evidence-file "$home/completed.txt" >/dev/null || fail 'action completion replay failed'
  assert_equals "$before" "$(cat "$home/data/backlog.md")" 'completion replay rewrote the receipt'
  if run_captain "$home" action-pending action-call; then fail 'completed action is still pending'; fi
  run_captain "$home" resolved action-call 1 || fail 'completed action does not resolve its dependency occurrence'
  out=$(tasks_in "$home" show real-work --full)
  assert_contains "$out" 'state: queued' 'action completion completed actual work'
  assert_contains "$out" 'blocked: no' 'action completion did not release dependent work'
  pass 'explicit action persists across read/ACK/open/dismiss and resolves only with authoritative, guarded, idempotent completion'
}

test_moot_retirement_waits_for_all_work_and_preserves_evidence() {
  local home kind call before out snapshot
  home=$(make_home moot-lifecycle)
  tasks_in "$home" add origin 'Origin with a completed report' --kind scout --repo sample >/dev/null
  tasks_in "$home" "done" origin >/dev/null
  for kind in question action; do
    call="$kind-call"
    if [ "$kind" = action ]; then
      run_captain "$home" hold "$call" --title 'Act in chat' --reason 'Pending action' --repo sample --origin origin --action fixture --category captain-only-fact --challenge fixture \
        --call-kind action --instruction 'Confirm the requested permission in chat.' --where chat >/dev/null || fail 'action fixture failed'
    else
      run_captain "$home" hold "$call" --title 'Choose the approach' --reason 'Pending choice' --repo sample --origin origin \
        "${FM_TEST_CALL[@]}" >/dev/null || fail 'question fixture failed'
    fi
    tasks_in "$home" add "$kind-middle" 'Closed intermediate work' --kind ship --repo sample >/dev/null
    tasks_in "$home" block "$kind-middle" --by "$call" >/dev/null
    tasks_in "$home" "done" "$kind-middle" >/dev/null
    tasks_in "$home" add "$kind-last" 'Still needed downstream' --kind residual --repo sample >/dev/null
    tasks_in "$home" block "$kind-last" --by "$kind-middle" >/dev/null
    before=$(cat "$home/data/backlog.md")
    if run_captain "$home" retire-moot "$call" >/dev/null 2>&1; then fail 'active transitive work was retired'; fi
    run_captain "$home" sweep-moot >/dev/null || fail 'sweep rejected an active call'
    assert_equals "$before" "$(cat "$home/data/backlog.md")" 'active graph was mutated'
    FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" "done" "$kind-last" >/dev/null \
      || fail 'last work close did not sweep moot calls'
    out=$(tasks_in "$home" show "$call" --full)
    assert_contains "$out" 'state: done' 'moot call remained visible'
    assert_contains "$out" 'Resolution mode: reconciled' 'retirement claimed a human answer/completion'
    assert_contains "$out" 'Reconciliation evidence:' 'retirement omitted evidence label'
    assert_contains "$out" 'Origin: origin' 'retirement lost origin'
    assert_contains "$out" "$kind-middle" 'retirement lost closed intermediate evidence'
    assert_contains "$out" "$kind-last" 'retirement lost downstream evidence'
    assert_not_contains "$out" 'Captain decision:' 'retirement invented a captain answer'
    run_captain "$home" resolved "$call" 1 || fail 'retirement did not settle its occurrence'
    if run_captain "$home" action-pending "$call"; then fail 'retired action still pending'; fi
    before=$(cat "$home/data/backlog.md")
    run_captain "$home" retire-moot "$call" >/dev/null || fail 'moot retirement retry failed'
    run_captain "$home" sweep-moot >/dev/null || fail 'moot sweep retry failed'
    assert_equals "$before" "$(cat "$home/data/backlog.md")" 'retirement replay rewrote evidence'
    assert_present "$home/data/$call/captain-call.json" 'retirement deleted the original card'
  done
  snapshot=$(FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" work snapshot)
  printf '%s' "$snapshot" | jq -e '[.tasks[] | select(.key == "task:question-call" or .key == "task:action-call") | .state == "done" and (.question.open | not)] | length == 2 and all' >/dev/null \
    || fail 'work projection still asks for retired calls'
  pass 'questions/actions retire only after origin and every transitive gate close, with durable idempotent evidence'
}

test_moot_retirement_keeps_standalone_answers_and_unverified_origins() {
  local home id before
  home=$(make_home moot-conservative)
  tasks_in "$home" add origin 'Finished investigation' --kind scout --repo sample >/dev/null
  tasks_in "$home" "done" origin >/dev/null
  for id in standalone answered missing; do
    FM_CAPTAIN_HOLD_NOW=2020-01-01T00:00:00Z run_captain "$home" hold "$id" --title "Call $id" --reason 'Pending choice' --repo sample \
      --origin "$(if [ "$id" = missing ]; then printf missing-origin; else printf origin; fi)" \
      "${FM_TEST_CALL[@]}" >/dev/null || fail 'conservative fixture failed'
  done
  tasks_in "$home" add gated 'Completed gated work' --kind ship --repo sample >/dev/null
  tasks_in "$home" block gated --by missing >/dev/null
  tasks_in "$home" block gated --by answered >/dev/null
  tasks_in "$home" "done" gated >/dev/null
  tasks_in "$home" add active-origin 'Still needed origin' --kind ship --repo sample >/dev/null
  run_captain "$home" hold active-origin-call --title 'Still needed choice' --reason 'Pending origin' --repo sample \
    --origin active-origin "${FM_TEST_CALL[@]}" >/dev/null
  tasks_in "$home" add closed-gate 'Finished dependent work' --kind ship --repo sample >/dev/null
  tasks_in "$home" block closed-gate --by active-origin-call >/dev/null
  tasks_in "$home" "done" closed-gate >/dev/null
  printf 'Keep the result for later.\n' > "$home/answer.txt"
  run_captain "$home" answer answered --decision-file "$home/answer.txt" >/dev/null || fail 'answer fixture failed'
  # Even a corrupted historical close/reopen cannot turn actual words into moot evidence.
  tasks_in "$home" reopen answered >/dev/null
  before=$(cat "$home/data/backlog.md")
  run_captain "$home" sweep-moot >/dev/null || fail 'conservative sweep failed'
  assert_equals "$before" "$(cat "$home/data/backlog.md")" 'sweep retired a standalone/answered/unverifiable call'
  for id in standalone answered missing active-origin-call; do
    if run_captain "$home" retire-moot "$id" >/dev/null 2>&1; then fail "unsafe retirement accepted: $id"; fi
  done
  printf 'This call has been superseded by the replacement decision.\n' > "$home/superseded.txt"
  tasks_in "$home" add replacement 'Replacement work' --kind ship --repo sample >/dev/null
  run_captain "$home" retire-moot active-origin-call --superseded-by replacement --evidence-file "$home/superseded.txt" >/dev/null \
    || fail 'explicit verified supersession was refused'
  assert_contains "$(tasks_in "$home" show active-origin-call --full)" 'Explicitly superseded by: replacement' 'supersession evidence was lost'
  # A new hold is distinct from retrying an interrupted close.
  tasks_in "$home" reopen active-origin-call >/dev/null
  FM_CAPTAIN_HOLD_NOW=2026-12-01T12:00:00Z run_captain "$home" hold active-origin-call --reason 'A fresh choice' "${FM_TEST_CALL[@]}" >/dev/null
  before=$(cat "$home/data/backlog.md")
  run_captain "$home" sweep-moot >/dev/null || fail 'fresh hold sweep failed'
  assert_equals "$before" "$(cat "$home/data/backlog.md")" 'old retirement closed a fresh hold'
  pass 'standalone calls, real answers, missing origins and new hold lifecycles stay intact; explicit supersession records its evidence'
}

test_session_reconcile_sweeps_moot_calls_without_worker_records() {
  local home out
  home=$(make_home moot-session)
  tasks_in "$home" add origin 'Completed origin' --kind ship --repo sample >/dev/null
  tasks_in "$home" "done" origin >/dev/null
  run_captain "$home" hold stale --title 'Obsolete action' --reason 'Act in chat' --repo sample --origin origin --action fixture --category captain-only-fact --challenge fixture \
    --call-kind action --instruction 'Confirm the obsolete request.' --where chat >/dev/null
  tasks_in "$home" add gated 'Superseded residual' --kind residual --repo sample >/dev/null
  tasks_in "$home" block gated --by stale >/dev/null
  tasks_in "$home" "done" gated >/dev/null
  out=$(PATH="$home/fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_BOOTSTRAP_NETWORK=skip "$ROOT/bin/fm-bootstrap.sh" 2>&1) || fail "session reconciliation failed: $out"
  assert_contains "$out" 'retired-moot: stale' 'session reconcile did not sweep without worker metadata'
  assert_contains "$(tasks_in "$home" show stale --full)" 'state: done' 'session left stale action open'
  pass 'same-home session reconciliation retires moot calls even after worker metadata is gone'
}

test_moot_retirement_recovers_close_failures_and_refuses_unreadable_graphs() {
  local home out before
  home=$(make_home moot-retry)
  tasks_in "$home" add origin 'Completed origin' --kind ship --repo sample >/dev/null
  tasks_in "$home" "done" origin >/dev/null
  run_captain "$home" hold stale --title 'Obsolete action' --reason 'Act in chat' --repo sample --origin origin --action fixture --category captain-only-fact --challenge fixture \
    --call-kind action --instruction 'Confirm the obsolete request.' --where chat >/dev/null
  tasks_in "$home" add gated 'Completed gated work' --kind residual --repo sample >/dev/null
  tasks_in "$home" block gated --by stale >/dev/null
  tasks_in "$home" "done" gated --keep 0 >/dev/null
  request_reconciles "$home" retry-board stale >/dev/null || fail 'could not record board request'
  cat > "$home/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
if [ "$1" = done ] && [ "$2" = stale ] && [ ! -e "$FM_HOME/failed-close" ]; then
  touch "$FM_HOME/failed-close"
  exit 1
fi
if [ "$1" = list ] && [ -e "$FM_HOME/fail-list" ]; then
  printf 'count: 2\ntasks[2]{id,state,kind,repo,title,deps,hold_kind}:\n  partial,done,ship,sample,Partial,none,"-"\n'
  exit 0
fi
exec "$REAL_TASKS_AXI" "$@"
SH
  chmod +x "$home/fakebin/tasks-axi"
  if run_captain "$home" retire-moot stale >/dev/null 2>&1; then fail 'failed close passed retirement'; fi
  out=$(tasks_in "$home" show stale --full)
  assert_contains "$out" 'state: queued' 'failed retirement claimed Done'
  assert_contains "$out" 'Resolution mode: reconciled' 'failed close lost its durable evidence'
  assert_present "$home/state/reconcile-requests/stale.request" 'failed close lost pending request'
  touch "$home/fail-list"
  before=$(cat "$home/data/backlog.md")
  if run_captain "$home" sweep-moot >/dev/null 2>&1; then fail 'incomplete graph was accepted'; fi
  assert_equals "$before" "$(cat "$home/data/backlog.md")" 'invalid graph changed pending retirement'
  rm -f -- "$home/fail-list"
  run_captain "$home" sweep-moot >/dev/null || fail 'sweep did not recover interrupted close'
  out=$(tasks_in "$home" show stale --full)
  assert_contains "$out" 'state: done' 'retry left obsolete action open'
  assert_equals 1 "$(printf '%s' "$out" | grep -o 'Resolution mode: reconciled' | wc -l | tr -d ' ')" 'retry duplicated evidence'
  assert_absent "$home/state/reconcile-requests/stale.request" 'retirement left pending board request'
  pass 'interrupted retirement retries once, preserves pending evidence and refuses incomplete graph reads'
}

test_moot_sweep_finishes_a_saved_retirement_after_the_graph_grows() {
  local home out
  home=$(make_home moot-saved-grown)
  tasks_in "$home" add origin 'Completed origin' --kind ship --repo sample >/dev/null
  tasks_in "$home" "done" origin >/dev/null
  run_captain "$home" hold stale --title 'Obsolete action' --reason 'Act in chat' --repo sample --origin origin --action fixture --category captain-only-fact --challenge fixture \
    --call-kind action --instruction 'Confirm the obsolete request.' --where chat >/dev/null
  tasks_in "$home" add gated 'Completed gated work' --kind residual --repo sample >/dev/null
  tasks_in "$home" block gated --by stale >/dev/null
  tasks_in "$home" "done" gated --keep 0 >/dev/null
  cat > "$home/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
if [ "$1" = done ] && [ "$2" = stale ] && [ ! -e "$FM_HOME/failed-close" ]; then
  touch "$FM_HOME/failed-close"
  exit 1
fi
exec "$REAL_TASKS_AXI" "$@"
SH
  chmod +x "$home/fakebin/tasks-axi"
  if run_captain "$home" retire-moot stale >/dev/null 2>&1; then fail 'failed close passed retirement'; fi
  # Work that joins the call's graph after its evidence was saved no longer
  # proves the call moot, but the saved retirement is still finished.
  tasks_in "$home" add late 'Later gated work' --kind residual --repo sample >/dev/null
  tasks_in "$home" block late --by stale >/dev/null
  out=$(tasks_in "$home" show stale --full)
  # The saved evidence also says 'Origin state: done', so match the row's line.
  printf '%s\n' "$out" | grep -qx '  state: queued' || fail 'the interrupted retirement claimed Done'
  run_captain "$home" sweep-moot >/dev/null || fail 'sweep failed beside a saved retirement'
  out=$(tasks_in "$home" show stale --full)
  printf '%s\n' "$out" | grep -qx '  state: done' || fail 'the sweep skipped a saved retirement whose graph grew'
  assert_equals 1 "$(printf '%s' "$out" | grep -o 'Resolution mode: reconciled' | wc -l | tr -d ' ')" 'the sweep duplicated evidence'
  pass 'moot sweep finishes a saved retirement after later work joins its graph'
}

test_teardown_sweeps_moot_calls_with_archived_origins() {
  local home id wt out
  home=$(make_home moot-teardown)
  tasks_in "$home" add origin 'Archived origin' --kind ship --repo sample >/dev/null
  run_captain "$home" hold stale --title 'Obsolete action' --reason 'Act in chat' --repo sample --origin origin --action fixture --category captain-only-fact --challenge fixture \
    --call-kind action --instruction 'Confirm the obsolete request.' --where chat >/dev/null
  # A normal retention operation archives the origin through its public owner.
  tasks_in "$home" "done" origin --keep 0 >/dev/null || fail 'could not archive origin'
  id=gated
  wt="$home/projects/$id"
  fm_git_worktree "$home/projects/sample" "$wt" "fm/$id"
  mkdir -p "$home/data/$id"
  tasks_in "$home" add "$id" 'Finished gated investigation' --kind scout --repo sample --start >/dev/null
  tasks_in "$home" block "$id" --by stale >/dev/null
  write_origin_meta "$home" "$id" scout "$home/data" "$wt"
  printf 'done: report complete\n' > "$home/state/$id.status"
  printf '# Finished gated investigation\n' > "$home/data/$id/report.md"
  run_captain "$home" complete "$id" --none >/dev/null || fail 'inventory completion failed'
  out=$(run_teardown "$home" "$id" 2>&1) || fail "teardown failed: $out"
  assert_contains "$out" 'retired-moot: stale' 'teardown did not sweep moot calls'
  assert_contains "$(tasks_in "$home" show stale --full)" 'state: done' 'archived origin prevented retirement'
  pass 'teardown retires obsolete calls using verifiable archived-origin evidence'
}

test_moot_origin_proof_never_falls_back_from_current_work_to_an_old_archive() {
  local home before
  home=$(make_home moot-origin-proof)
  tasks_in "$home" add origin 'Historical origin' --kind ship --repo sample >/dev/null
  tasks_in "$home" "done" origin --keep 0 >/dev/null
  tasks_in "$home" add origin 'Current live origin' --kind ship --repo sample >/dev/null
  run_captain "$home" hold call --title 'Still needed action' --reason 'Act in chat' --repo sample --origin origin --action fixture --category captain-only-fact --challenge fixture \
    --call-kind action --instruction 'Confirm the current request.' --where chat >/dev/null
  tasks_in "$home" add gated 'Closed gated work' --kind residual --repo sample >/dev/null
  tasks_in "$home" block gated --by call >/dev/null
  tasks_in "$home" "done" gated >/dev/null
  cat > "$home/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
if [ "$1" = show ] && [ "$2" = origin ] && [ "$PWD" = "$FM_HOME" ]; then
  printf 'code: NOT_FOUND\n'
  exit 1
fi
exec "$REAL_TASKS_AXI" "$@"
SH
  chmod +x "$home/fakebin/tasks-axi"
  before=$(cat "$home/data/backlog.md")
  if run_captain "$home" retire-moot call >/dev/null 2>&1; then
    fail 'an unreadable live origin was replaced by an older archived Done record'
  fi
  assert_equals "$before" "$(cat "$home/data/backlog.md")" 'an old archive retired current work'
  tasks_in "$home" "done" origin --keep 0 >/dev/null
  run_captain "$home" retire-moot call >/dev/null || fail 'latest archived Done origin was not accepted'
  assert_contains "$(tasks_in "$home" show call --full)" 'state: done' 'latest canonical Done proof left the call open'
  pass 'origin proof prefers current canonical state and never substitutes an older archive after a failed individual read'
}

test_moot_sweep_reads_archive_only_for_current_calls() {
  local home archive
  home=$(make_home moot-archive-scope)
  archive="$home/data/done-archive.md"
  tasks_in "$home" add unrelated 'Unrelated work' --kind ship --repo sample >/dev/null
  cp "$home/data/backlog.md" "$home/old-backlog.md"
  ln -s "$home/old-backlog.md" "$archive"
  run_captain "$home" sweep-moot >/dev/null || fail 'an irrelevant archive prevented an empty sweep'
  run_captain "$home" hold current-call --title 'A current call' --reason 'Pending choice' --repo sample \
    "${FM_TEST_CALL[@]}" >/dev/null || fail 'current-call fixture failed'
  if run_captain "$home" sweep-moot >/dev/null 2>&1; then
    fail 'an unsafe archive was ignored when checking a current call'
  fi
  rm -f -- "$archive"
  printf '## Archived 2026-01-01\n\n- [x] old-work - Earlier result (kind: ship) (done 2026-01-01)\n' > "$archive"
  cat > "$home/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
case "$*" in list*'fm-captain-hold-archive.'*) : > "$FM_HOME/archive-read" ;; esac
exec "$REAL_TASKS_AXI" "$@"
SH
  chmod +x "$home/fakebin/tasks-axi"
  run_captain "$home" sweep-moot >/dev/null || fail 'sweep over a dependency-free archive failed'
  assert_absent "$home/archive-read" 'sweep parsed an archive with no dependency edges'
  printf '%s\n' '- [x] gated - Archived result blocked-by: current-call (kind: ship) (done 2026-01-01)' >> "$archive"
  run_captain "$home" sweep-moot >/dev/null || fail 'sweep over an archived dependency failed'
  assert_present "$home/archive-read" 'sweep skipped an archived dependency edge'
  pass 'moot sweep validates unsafe archives and reads the archive when it can extend a current call graph'
}

if [ "${FM_CAPTAIN_HOLD_TEST_MOOT:-}" = archive-scope ]; then
  test_moot_sweep_reads_archive_only_for_current_calls
  exit 0
fi

if [ "${FM_CAPTAIN_HOLD_TEST_MOOT:-}" = origin-proof ]; then
  test_moot_origin_proof_never_falls_back_from_current_work_to_an_old_archive
  exit 0
fi

if [ -n "${FM_CAPTAIN_HOLD_TEST_MOOT:-}" ]; then
  if [ "$FM_CAPTAIN_HOLD_TEST_MOOT" != recovery ]; then
    test_moot_sweep_reads_archive_only_for_current_calls
    test_moot_retirement_waits_for_all_work_and_preserves_evidence
    test_moot_retirement_keeps_standalone_answers_and_unverified_origins
    test_session_reconcile_sweeps_moot_calls_without_worker_records
    test_moot_origin_proof_never_falls_back_from_current_work_to_an_old_archive
  fi
  if [ "$FM_CAPTAIN_HOLD_TEST_MOOT" != core ]; then
    test_moot_retirement_recovers_close_failures_and_refuses_unreadable_graphs
    test_teardown_sweeps_moot_calls_with_archived_origins
    test_explicit_action_persists_until_authoritative_completion
    test_reconcile_closes_with_evidence_or_keeps_the_call_open
    test_archived_answered_hold_still_satisfies_the_gate
    test_archived_answer_in_a_user_configured_archive_satisfies_the_gate
  fi
  exit 0
fi

if [ "${FM_CAPTAIN_HOLD_TEST_CAPABILITIES:-}" = 1 ]; then
  test_approval_capability
  exit 0
fi

if [ "${FM_CAPTAIN_HOLD_TEST_ACTION:-}" = 1 ]; then
  test_explicit_action_persists_until_authoritative_completion
  test_hold_requires_real_choices_or_a_recorded_escape
  test_structured_call_fields_reach_the_snapshots
  test_structured_call_answer_by_option_id
  exit 0
fi

if [ "${FM_CAPTAIN_HOLD_TEST_ANSWER_DELIVERY:-}" = 1 ]; then
  test_expected_identity_corrections
  test_free_answer_attachments_and_correction
  test_saved_answer_waits_for_application_without_reasking
  test_answer_records_and_closes
  test_release_frees_held_work
  exit 0
fi

if [ "${1:-}" = --intake-cas ] || [ "${FM_CAPTAIN_HOLD_TEST_INTAKE_CAS:-}" = 1 ] \
  || [ "${FM_CAPTAIN_HOLD_TEST_INTAKE_CAS:-}" = core ]; then
  test_expected_identity_intakes
  test_expected_identity_corrections
  test_expected_identity_secondmate
  test_expected_identity_waits_for_control_lock
  test_expected_identity_backend_failures
  if [ "${FM_CAPTAIN_HOLD_TEST_INTAKE_CAS:-}" != core ]; then
    test_answer_records_and_closes
    test_release_frees_held_work
    test_undeclared_close_releases_in_flight_work
    test_reconcile_requests_wake_the_owner_and_retry
    test_reconcile_never_closes_through_the_keyed_answer_intake
  fi
  exit 0
fi

# A new hold tells the captain once through the notification command; a repeat
# of the active hold and a dated deferral stay silent.
test_new_hold_notifies_the_captain_once() {
  local home sink
  home=$(make_home hold-notice)
  sink="$home/notices"
  printf '["%s","-c","import sys; open(sys.argv[1],\\"a\\").write(sys.argv[-2]+\\"|\\"+sys.argv[-1]+\\"\\\\n\\")","%s"]\n' \
    "$(command -v python3)" "$sink" > "$home/config/notification-command.json"
  run_captain "$home" hold notice-call "${FM_TEST_CALL[@]}" --title "Choose the route" \
    --reason "route choice pending" --repo sample >/dev/null || fail "hold failed"
  [ "$(grep -c '^captain-question|Needs your answer: Choose the route - Which way should this go?$' "$sink" 2>/dev/null)" = 1 ] \
    || fail "a new hold did not notify the captain once: $(cat "$sink" 2>/dev/null)"
  run_captain "$home" hold notice-call "${FM_TEST_CALL[@]}" --title "Choose the route" \
    --reason "route choice pending" --repo sample >/dev/null || fail "repeat hold failed"
  run_captain "$home" hold later-call "${FM_TEST_CALL[@]}" --title "Revisit later" \
    --reason "deferred" --repo sample --until 2099-01-01 >/dev/null || fail "dated hold failed"
  [ "$(wc -l < "$sink" | tr -d ' ')" = 1 ] || fail "a repeat or deferred hold notified again: $(cat "$sink")"
  pass "a new hold notifies the captain once; repeats and deferrals stay silent"
}

# Each part keeps the full lifecycle coverage below the per-script time bound.
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 0 ]; then
  test_moot_retirement_waits_for_all_work_and_preserves_evidence
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 1 ]; then
  test_moot_retirement_keeps_standalone_answers_and_unverified_origins
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 2 ]; then
  test_session_reconcile_sweeps_moot_calls_without_worker_records
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 3 ]; then
  test_moot_origin_proof_never_falls_back_from_current_work_to_an_old_archive
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 4 ]; then
  test_moot_retirement_recovers_close_failures_and_refuses_unreadable_graphs
  test_moot_sweep_finishes_a_saved_retirement_after_the_graph_grows
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 5 ]; then
  test_teardown_sweeps_moot_calls_with_archived_origins
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 6 ]; then
  test_explicit_action_persists_until_authoritative_completion
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 7 ]; then
  test_expected_identity_intakes
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 55 ]; then
  test_expected_identity_secondmate
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 27 ]; then
  test_expected_identity_waits_for_control_lock
  test_expected_identity_backend_failures
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 28 ]; then
  test_structured_call_fields_reach_the_snapshots
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 24 ]; then
  FM_CAPTAIN_HOLD_REASON_MODE=tool test_hold_reason_round_trips_awkward_characters
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 25 ]; then
  FM_CAPTAIN_HOLD_REASON_MODE=manual test_hold_reason_round_trips_awkward_characters
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 26 ]; then
  FM_CAPTAIN_HOLD_REASON_MODE=fallback test_hold_reason_round_trips_awkward_characters
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 8 ]; then
  test_structured_call_answer_by_option_id
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 32 ]; then
  test_structured_call_follows_its_hold_lifecycle
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 33 ]; then
  test_hold_requires_real_choices_or_a_recorded_escape
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 29 ]; then
  test_independent_calls_from_one_origin_each_keep_their_card
  test_work_item_blocked_by_several_calls_waits_for_every_answer
  test_structured_call_reaches_parent_bearings_from_a_secondmate
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 9 ]; then
  FM_HOLD_ORIGIN_PHASE=new FM_HOLD_ORIGIN_TIMING=plain test_hold_origins_precede_backend_holds
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 43 ]; then
  FM_HOLD_ORIGIN_PHASE=new FM_HOLD_ORIGIN_TIMING=dated test_hold_origins_precede_backend_holds
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 44 ]; then
  FM_HOLD_ORIGIN_PHASE=active FM_HOLD_ORIGIN_TIMING=plain test_hold_origins_precede_backend_holds
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 45 ]; then
  FM_HOLD_ORIGIN_PHASE=active FM_HOLD_ORIGIN_TIMING=dated test_hold_origins_precede_backend_holds
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 46 ]; then
  FM_HOLD_ORIGIN_PHASE=released FM_HOLD_ORIGIN_TIMING=plain FM_HOLD_ORIGIN_FAILURE=lookup test_hold_origins_precede_backend_holds
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 47 ]; then
  FM_HOLD_ORIGIN_PHASE=released FM_HOLD_ORIGIN_TIMING=dated FM_HOLD_ORIGIN_FAILURE=lookup test_hold_origins_precede_backend_holds
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 30 ]; then
  test_historical_self_inventory_has_workable_repair
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 40 ]; then
  test_inventory_compares_backend_identities
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 21 ]; then
  test_scout_recommendation_requires_followup
  test_origin_is_never_its_own_inventory_entry
  test_complete_refuses_an_entry_held_for_another_origin
  test_uninventoried_report_decision_refuses_completion
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 10 ]; then
  test_hold_decodes_a_bare_scalar_body_without_the_nonref_default
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 34 ]; then
  test_retained_body_keeps_its_utf8_bytes
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 35 ]; then
  test_completion_gate_attests_and_transfers
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 31 ]; then
  test_expected_identity_corrections
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 41 ]; then
  test_free_answer_attachments_and_correction
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 42 ]; then
  test_saved_answer_waits_for_application_without_reasking
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 11 ]; then
  test_answer_records_and_closes
  test_release_frees_held_work
  test_undeclared_close_releases_in_flight_work
  test_hold_stamp_precedes_hold_visibility
  test_interrupted_answer_preserves_hold_age
  test_deferral_leaves_captains_call_until_due
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 12 ]; then
  test_out_of_band_close_is_recordable
  test_visual_review_uses_shared_completion_owner
  test_none_inventory_and_resolved_prose_do_not_create_holds
  test_terminal_single_owner_status_decision_does_not_block_empty_inventory
  test_secondmate_hold_stays_in_authoritative_home
  test_secondmate_home_publishes_holds_and_answers
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 13 ]; then
  test_secondmate_reconcile_publishes_before_request_retirement
  test_bound_channel_answers_close_at_answer_time
  test_reconcile_requests_wake_the_owner_and_retry
  test_reconcile_retry_after_public_ack
  test_reconcile_never_closes_through_the_keyed_answer_intake
  test_normal_answers_retire_pending_reconcile_requests
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 14 ]; then
  test_reconcile_closes_with_evidence_or_keeps_the_call_open
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 48 ]; then
  test_reconcile_outcomes_retry_partial_failures_once
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 49 ]; then
  test_unbound_source_closes_no_hold
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 22 ]; then
  test_legacy_identities_keep_working
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 36 ]; then
  test_board_answer_reaches_the_keyed_answer_intake
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 37 ]; then
  test_chat_channel_feeds_the_same_keyed_answer_intake
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 15 ]; then
  test_origin_slug_validation_precedes_path_construction
  test_status_resolution_over_an_open_hold_is_signalled
  test_legitimate_holds_produce_no_divergence_signal
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 23 ]; then
  test_teardown_never_closes_a_captain_held_task
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 38 ]; then
  test_retained_row_artifacts_survive_captain_answers
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 39 ]; then
  test_interrupted_cleanup_keeps_the_captain_call_recoverable
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 16 ]; then
  test_answer_before_cleanup_replay_preserves_the_retained_report
  test_answer_before_cleanup_replay_notes_a_retained_gerrit_change
  test_unusable_pending_close_record_names_its_reason
  test_relocated_report_does_not_wedge_an_answer_before_replay
  test_teardown_retains_captain_calls_in_a_relocated_backlog
  test_teardown_retains_a_gerrit_captain_call_with_its_change_url
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 17 ]; then
  test_merge_approval_releases_before_zero_done_retention
  test_pr_merge_entrypoint_refuses_a_captain_held_task
  test_local_merge_entrypoint_refuses_a_captain_held_task
  test_pr_merge_entrypoint_separates_an_unreadable_record_from_an_absent_one
  test_local_merge_entrypoint_separates_an_unreadable_record_from_an_absent_one
  test_merge_entrypoints_validate_identity_and_state_before_locking
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 18 ]; then
  test_merge_entrypoints_refuse_a_reused_task_incarnation
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 50 ]; then
  test_merge_entrypoints_serialize_forced_teardown_before_task_reads
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 51 ]; then
  test_released_merge_passes_the_entrypoint_and_lands
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 52 ]; then
  test_teardown_refuses_a_ship_when_the_captain_hold_cannot_be_read
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 53 ]; then
  test_verify_resolves_a_hold_migrated_to_beads_notes
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 54 ]; then
  test_verify_resolves_a_hold_migrated_under_the_configured_prefix
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 19 ]; then
  test_marker_noted_row_wins_over_a_prefix_namesake
  test_complete_accepts_a_migrated_inventory_on_beads
  test_verify_names_the_unresolvable_legacy_id_once
  test_verify_resolves_a_pre_collapse_key_through_its_derived_marker
  test_captain_hold_mutations_address_the_beads_backend
  test_hold_creates_a_captain_row_when_beads_requires_due_without_custom_type
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 20 ]; then
  test_archived_answered_hold_still_satisfies_the_gate
  test_archived_answer_in_a_user_configured_archive_satisfies_the_gate
fi

if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 56 ]; then
  FM_HOLD_ORIGIN_PHASE=released FM_HOLD_ORIGIN_TIMING=plain FM_HOLD_ORIGIN_FAILURE=write test_hold_origins_precede_backend_holds
fi

if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 57 ]; then
  FM_HOLD_ORIGIN_PHASE=released FM_HOLD_ORIGIN_TIMING=plain FM_HOLD_ORIGIN_FAILURE=hold test_hold_origins_precede_backend_holds
fi

if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 58 ]; then
  FM_HOLD_ORIGIN_PHASE=released FM_HOLD_ORIGIN_TIMING=dated FM_HOLD_ORIGIN_FAILURE=write test_hold_origins_precede_backend_holds
fi

if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 59 ]; then
  FM_HOLD_ORIGIN_PHASE=released FM_HOLD_ORIGIN_TIMING=dated FM_HOLD_ORIGIN_FAILURE=hold test_hold_origins_precede_backend_holds
fi

if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 60 ]; then
  FM_RETAINED_ARTIFACT_GROUP=rejected test_retained_row_artifacts_survive_captain_answers
fi

if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 61 ]; then
  FM_RETAINED_ARTIFACT_GROUP=approved test_retained_row_artifacts_survive_captain_answers
fi

if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 62 ]; then
  FM_RETAINED_ARTIFACT_GROUP=released test_retained_row_artifacts_survive_captain_answers
fi

test_standing_grants() {
  local home answer out
  home=$(make_home standing-grants)
  answer="$home/answer.txt"
  out=$(python3 "$ROOT/bin/fm-standing-grants.py" init "$home/data/standing-grants.json") || fail 'grant initialization failed'
  case "$out" in *STANDING_GRANTS_MIGRATION*) ;; *) fail 'migration was not announced' ;; esac
  python3 "$ROOT/bin/fm-standing-grants.py" migrated "$home/data/standing-grants.json" || fail 'migration completion failed'
  out=$(python3 "$ROOT/bin/fm-standing-grants.py" init "$home/data/standing-grants.json") || fail 'grant reinitialization failed'
  [ -z "$out" ] || fail 'completed migration was announced again'
  printf 'Sí, siempre.\n' > "$answer"
  run_captain "$home" hold grant-call --action 'remove clean idle copy' --category product-design \
    --challenge fixture --reason 'decide' --title 'Decision' --question 'Proceed?' \
    --option yes=Yes --option no=No >/dev/null || fail 'hold failed'
  run_captain "$home" answer grant-call --decision-file "$answer" --standing >/dev/null || fail 'standing answer failed'
  out=$(run_captain "$home" hold second --action 'remove clean idle copy' --reason 'decide' \
    --category product-design 2>&1) && fail 'covered action opened a hold'
  case "$out" in *'Sí, siempre.'*'act and report'*) ;; *) fail "grant refusal missing: $out" ;; esac
  run_captain "$home" hold reduction --action 'remove clean idle copy' --category requirement-reduction --challenge 'Captain must decide a requirement reduction' --reason 'Requirement would be reduced' --title 'Requirement' --question 'Reduce the requirement?' --option keep=Keep --option reduce=Reduce >/dev/null || fail 'standing grant blocked a requirement reduction hold'
  out=$(run_captain "$home" hold exception --action 'remove clean idle copy' --override-grant 'this copy has a distinct limit' \
    --category product-design --challenge fixture --reason decide --title Exception --question 'Proceed?' \
    --option yes=Yes --option no=No 2>&1) || fail "grant override failed: $out"
  printf '%s\n' "$out" | grep -F 'standing grant:' | grep -F 'override: this copy has a distinct limit' >/dev/null \
    || fail "grant override did not print its reason on the grant line: $out"
  python3 "$ROOT/bin/fm-standing-grants.py" add "$home/data/standing-grants.json" 'scoped action' 'sample' "$answer" '' || fail 'scoped grant setup failed'
  tasks_in "$home" add scoped-task 'Scoped task' --repo sample >/dev/null || fail 'scoped task setup failed'
  out=$(run_captain "$home" hold scoped-task --action 'scoped action' --reason decide --category product-design 2>&1) \
    && fail 'scope was not resolved from the existing task'
  case "$out" in *'act and report'*) ;; *) fail "scope refusal missing: $out" ;; esac
  run_captain "$home" hold legacy --action 'older action' --category product-design --challenge fixture \
    --reason decide --title Legacy --question 'Proceed?' --option yes=Yes --option no=No >/dev/null || fail 'legacy fixture hold failed'
  python3 - "$home/data/legacy/captain-call.json" <<'PYLEGACY'
import json, sys
from pathlib import Path
path = Path(sys.argv[1])
record = json.loads(path.read_text())
record.pop('grant_action')
path.write_text(json.dumps(record))
PYLEGACY
  run_captain "$home" answer legacy --decision-file "$answer" --standing --action 'older action' >/dev/null \
    || fail 'standing answer to an older call failed'
  python3 "$ROOT/bin/fm-standing-grants.py" match "$home/data/standing-grants.json" 'older action' '' >/dev/null \
    || fail 'older call did not record its standing grant'
  run_captain "$home" hold retro --action 'retro action' --category product-design --challenge fixture \
    --reason decide --title Retro --question 'Proceed?' --option yes=Yes --option no=No >/dev/null || fail 'retro fixture hold failed'
  tasks_in "$home" "done" retro >/dev/null || fail 'retro fixture close failed'
  run_captain "$home" answer retro --decision-file "$answer" --standing >/dev/null || fail 'retro standing answer failed'
  python3 "$ROOT/bin/fm-standing-grants.py" match "$home/data/standing-grants.json" 'retro action' '' >/dev/null \
    || fail 'retro standing answer did not record its grant'
  pass 'standing answers, older calls and project-scoped grants prevent the next hold'
}

test_question_guard() {
  local home
  home=$(make_home question-guard)
  git init -q "$home"
  : > "$home/AGENTS.md"
  ln -s "$ROOT/bin" "$home/bin"
  ln -s /bin/bash "$home/fake-claude"
  printf 'Sí, siempre.\n' > "$home/answer.txt"
  python3 "$ROOT/bin/fm-standing-grants.py" add "$home/data/standing-grants.json" 'remove clean idle copy' '' "$home/answer.txt" '' || fail 'grant setup failed'
  # shellcheck disable=SC2016 # Variables belong to the fake harness shell.
  FM_HOME="$home" FM_ROOT_OVERRIDE="$home" TEST_CODE="$ROOT" "$home/fake-claude" -c '
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    # Keep the watcher projection current so a stale backlog cannot block
    # Stop independently of the question being tested.
    refresh_queue() (
      . "$TEST_CODE/bin/fm-watch.sh"
      plan=$(bash "$TEST_CODE/bin/fm-tasks-axi.sh" work continuations --poll) || exit 1
      fm_primary_backlog_tick "$plan"
    )
    refresh_queue || exit 30
    payload="{\"last_assistant_message\":\"The work is complete.\",\"stop_hook_active\":false}"
    printf "%s" "$payload" | bash "$TEST_CODE/bin/fm-turnend-guard.sh" --claude >/dev/null
    [ "$?" = 0 ] || exit 25
    payload="{\"last_assistant_message\":\"See https://example.test/?view=details\",\"stop_hook_active\":false}"
    printf "%s" "$payload" | bash "$TEST_CODE/bin/fm-turnend-guard.sh" --claude >/dev/null 2>&1
    [ "$?" = 0 ] || exit 27
    for offer in "¿Seguimos?" "Should I continue?" "Listo:\\n1. Arreglé A\\n2. Probé B\\n\\n¿Quieres que siga?"; do
      payload="{\"last_assistant_message\":\"$offer\",\"stop_hook_active\":false}"
      printf "%s" "$payload" | bash "$TEST_CODE/bin/fm-turnend-guard.sh" --claude >/dev/null 2>"$FM_HOME/offer.err"
      [ "$?" = 0 ] || exit 11
      [ ! -s "$FM_HOME/offer.err" ] || exit 28
    done
    cat "$FM_HOME/state/.lock" > "$FM_HOME/state/.captain-question-block"
    payload="{\"last_assistant_message\":\"¿Cuál prefieres?\\n1. Fusionar ahora (recomendada)\\n2. Esperar\",\"stop_hook_active\":false}"
    printf "%s" "$payload" | bash "$TEST_CODE/bin/fm-turnend-guard.sh" --claude >/dev/null 2>&1
    [ "$?" = 2 ] || exit 29
    context=$(bash "$TEST_CODE/bin/fm-question-turn-reset.sh") || exit 15
    case "$context" in *"remove clean idle copy"*) ;; *) exit 17 ;; esac
    printf "%s" "$payload" | bash "$TEST_CODE/bin/fm-turnend-guard.sh" --claude >/dev/null 2>&1
    [ "$?" = 2 ] || exit 16
    printf "%s" "$payload" | bash "$TEST_CODE/bin/fm-turnend-guard.sh" --claude >/dev/null 2>&1
    [ "$?" = 0 ] || exit 12
    bash "$TEST_CODE/bin/fm-question-turn-reset.sh" >/dev/null || exit 20
    payload="{\"last_assistant_message\":\"Dime si debo continuar.\",\"stop_hook_active\":false}"
    printf "%s" "$payload" | bash "$TEST_CODE/bin/fm-turnend-guard.sh" --claude >/dev/null 2>&1
    [ "$?" = 0 ] || exit 26
    payload="{\"last_assistant_message\":\"Which option?\\n  a) Merge\\n  b) Wait\",\"stop_hook_active\":false}"
    printf "%s" "$payload" | bash "$TEST_CODE/bin/fm-turnend-guard.sh" --claude >/dev/null 2>&1
    [ "$?" = 2 ] || exit 21
    bash "$TEST_CODE/bin/fm-question-turn-reset.sh" >/dev/null || exit 22
    bash "$TEST_CODE/bin/fm-captain-hold.sh" hold guard-call --action test --reason test \
      --title Test --category product-design --challenge test --question Test --option yes=Yes --option no=No >/dev/null || exit 13
    refresh_queue || exit 31
    printf "%s" "$payload" | bash "$TEST_CODE/bin/fm-turnend-guard.sh" --claude >/dev/null 2>&1
    [ "$?" = 0 ] || exit 14
    bash "$TEST_CODE/bin/fm-question-turn-reset.sh" >/dev/null || exit 24
    bash "$TEST_CODE/bin/fm-captain-hold.sh" hold guard-call --action test --reason repeat --category product-design >/dev/null || exit 18
    printf "%s" "$payload" | bash "$TEST_CODE/bin/fm-turnend-guard.sh" --claude >/dev/null 2>&1
    [ "$?" = 2 ] || exit 19
  ' || fail "question guard: offers must end silently; an unheld decision with options blocks once (exit $?)"
  pass 'question guard lets offers end silently and blocks an unheld decision with options once'
}

if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 64 ]; then
  test_standing_grants
fi
if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 65 ]; then
  test_question_guard
fi

if [ "${FM_CAPTAIN_HOLD_TEST_PART:-0}" = 63 ]; then
  test_new_hold_notifies_the_captain_once
fi
