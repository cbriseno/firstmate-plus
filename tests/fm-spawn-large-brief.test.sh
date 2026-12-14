#!/usr/bin/env bash
# tests/fm-spawn-large-brief.test.sh - a Codex worker whose launch brief is too
# large for one command-line argument still starts, with the brief behind the
# record-backed doorbell; an ordinary brief still rides the launch inline.
#
# Drives the real spawn against a fake pane, then EXECUTES the launch command
# the pane received with the codex binary replaced by a probe that reports its
# last argument. Linux refuses any single argument over 128 KiB, so a relayed
# brief past that once left its pane at a shell: "Argument list too long".
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-spawn-large-brief)

prepare_reviewed_launch() {  # <home> <ship-id> <project>
  local home=$1 id=$2 project=$3 subject report_hash
  printf 'backend = "markdown"\n[markdown]\npath = "data/backlog.md"\n' > "$home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  printf '%s\n' "- project [local-only +yolo] - Fixture at $project" > "$home/data/projects.md"
  ln -s "$project" "$home/projects/project"
  cat >> "$home/data/$id/brief.md" <<EOF

# Definition of done
Delivery contract: mode=local-only
Ship branch: fm/$id
Dispatch harness: codex
Dispatch model: fixture-model
Dispatch effort: high

# Implementation dispatch
planner reviewer
EOF
  tasks() { FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" "$@"; }
  tasks add "$id" Implementation --repo project --kind ship >/dev/null || fail 'fixture: register the implementation'
  tasks add planner Planning --repo project --kind scout >/dev/null || fail 'fixture: register the plan scout'
  tasks add reviewer Review --repo project --kind scout >/dev/null || fail 'fixture: register the review scout'
  tasks block "$id" --by reviewer --because 'Independent review required' >/dev/null ||
    fail 'fixture: register the review dependency'
  mkdir -p "$home/data/planner" "$home/data/reviewer"
  printf 'Reviewed plan for the Codex receiver.\n' > "$home/data/planner/plan.md"
  printf 'Independent report for the Codex receiver.\n' > "$home/data/reviewer/report.md"
  tasks 'done' planner >/dev/null || fail 'fixture: close the planning scout'
  subject=$(tasks work dispatch-plan --task "$id") || fail 'fixture: get the review subject'
  report_hash=$(shasum -a 256 "$home/data/reviewer/report.md") || fail 'fixture: hash the report'
  jq --arg sha "${report_hash%% *}" '. + {verdict:"approved", review_report_sha256:$sha}' <<< "$subject" |
    FM_TASK_ID=reviewer tasks work dispatch-verdict --task "$id" |
    jq -e '.state == "applied"' >/dev/null || fail 'fixture: record the favorable review'
  tasks 'done' reviewer >/dev/null || fail 'fixture: close the review scout'
}

launch_case() {  # <name> <intent-bytes> -> sets HOME_DIR, PROBE_OUT
  local name=$1 bytes=$2 case_dir proj wt fakebin launchlog panelog id out status launch preamble
  case_dir="$TMP_ROOT/$name"
  HOME_DIR="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  launchlog="$case_dir/launch.log"
  panelog="$case_dir/pane.log"
  id="$name-a1"
  fakebin=$(fm_test_make_spawn_fakebin "$case_dir/fake")
  fm_test_spawn_home "$HOME_DIR" codex
  fm_git_worktree "$proj" "$wt" "wt-$name"
  git -C "$proj" config user.name "Firstmate Tests"
  git -C "$proj" config user.email "tests@example.invalid"
  fm_test_spawn_brief "$HOME_DIR" "$id" "$(head -c "$bytes" /dev/zero | tr '\0' 'b')"
  : > "$launchlog"
  : > "$panelog"
  if [ "$name" = reviewed ]; then
    prepare_reviewed_launch "$HOME_DIR" "$id" "$proj"
    mkdir -p "$HOME_DIR/user-home"
    out=$(FM_HOME="$HOME_DIR" HOME="$HOME_DIR/user-home" CODEX_HOME='' TMUX=fake,1,0 \
      FM_FAKE_PANE_PATH="$wt" PATH="$fakebin:$PATH" FM_FAKE_LAUNCH_LOG="$launchlog" FM_FAKE_PANE_LOG="$panelog" \
      bash "$ROOT/bin/fm-autodispatch.sh" "$id" 2>&1)
  else
    out=$(FM_FAKE_LAUNCH_LOG="$launchlog" FM_FAKE_PANE_LOG="$panelog" \
      fm_test_run_spawn "$HOME_DIR" "$wt" "$fakebin" --model fixture-model --effort high \
      "$id" "$proj" --mode no-mistakes --yolo off)
  fi
  status=$?
  expect_code 0 "$status" "$name: the spawn should succeed: $out"
  cat > "$fakebin/codex" <<'SH'
#!/bin/sh
for last in "$@"; do :; done
printf '%s\n' "$last" > "$PROBE_OUT"
SH
  chmod +x "$fakebin/codex"
  PROBE_OUT="$case_dir/probe.out"
  : > "$PROBE_OUT"
  launch=$(cat "$launchlog")
  preamble=$(grep '^export ' "$panelog")
  env -i HOME="$TMP_ROOT/pane-home" PATH="$fakebin:$PATH" TERM=xterm TMUX=synthetic-pane \
    PROBE_OUT="$PROBE_OUT" /bin/sh -c "$preamble
$launch" > "$case_dir/run.out" 2>&1 \
    || fail "$name: the emitted launch failed: $(tail -3 "$case_dir/run.out")"
}

test_oversized_brief_rides_the_doorbell() {
  local doorbell record resolved
  launch_case large 140000
  [ -s "$PROBE_OUT" ] || fail "the agent never started with a 140 KB brief: $(tail -3 "$TMP_ROOT/large/run.out")"
  doorbell=$(head -n 1 "$PROBE_OUT")
  case "$doorbell" in
    ": Firstmate operational input waiting: read '"*) ;;
    *) fail "an oversized brief was not passed as a doorbell: ${doorbell:0:120}" ;;
  esac
  [ "${#doorbell}" -lt 4096 ] || fail "the doorbell carried the brief itself (${#doorbell} bytes)"
  record=${doorbell#*read \'}; record=${record%%\'*}
  case "$record" in "$HOME_DIR/state/operational-inbox/"*) ;; *) fail "the doorbell names a record outside this home: $record" ;; esac
  [ "$(wc -c <"$record")" -lt 1024 ] || fail "the doorbell's record duplicated the brief"
  resolved="$TMP_ROOT/large/resolved"
  FM_HOME="$HOME_DIR" FM_TASK_ID=large-a1 "$ROOT/bin/fm-operational-input.sh" open "$record" > "$resolved" \
    || fail "the oversized launch reference could not be opened"
  cmp -s "$resolved" "$HOME_DIR/data/large-a1/launch-brief.md" || fail "the oversized launch lost body bytes"
  pass "a Codex launch brief over the argument limit starts the agent through the doorbell"
}

test_ordinary_brief_stays_inline() {
  launch_case small 2000
  grep -q 'bbbbbbbbbbbbbbbb' "$PROBE_OUT" || fail "an ordinary brief no longer rides the launch inline: $(head -c 200 "$PROBE_OUT")"
  [ "$("$ROOT/bin/fm-operational-input.sh" kind < "$PROBE_OUT")" = launch-brief ] ||
    fail "ordinary Codex launch lost the typed launch-brief envelope"
  [ ! -d "$HOME_DIR/state/operational-inbox" ] || fail "an ordinary Codex launch created an extra record"
  pass "an ordinary Codex launch brief still rides the launch inline"
}

test_reviewed_brief_is_pinned_for_automatic_codex_dispatch() {
  local doorbell record resolved
  command -v tasks-axi >/dev/null 2>&1 || { pass 'skipped reviewed dispatch (tasks-axi is not installed)'; return; }
  launch_case reviewed 2000
  doorbell=$(head -n 1 "$PROBE_OUT")
  case "$doorbell" in
    ": Firstmate operational input waiting: read '"*) ;;
    *) fail 'the reviewed Codex launch did not receive a pinned record' ;;
  esac
  record=${doorbell#*read \'}; record=${record%%\'*}
  resolved="$TMP_ROOT/reviewed/resolved"
  FM_HOME="$HOME_DIR" FM_TASK_ID=reviewed-a1 "$ROOT/bin/fm-operational-input.sh" open "$record" > "$resolved" ||
    fail 'the Codex receiver could not open its reviewed launch record'
  assert_grep 'Reviewed plan for the Codex receiver.' "$resolved" 'the pinned record lacks the reviewed plan'
  assert_grep 'Independent report for the Codex receiver.' "$resolved" 'the pinned record lacks the review report'
  pass 'automatic Codex dispatch executes a small reviewed launch through its pinned record'
}

test_oversized_brief_rides_the_doorbell
test_ordinary_brief_stays_inline
test_reviewed_brief_is_pinned_for_automatic_codex_dispatch
