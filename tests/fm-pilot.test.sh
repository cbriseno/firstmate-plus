#!/usr/bin/env bash
# Behavior tests for bin/fm-pilot.py, the model-chain A/B pilot: provider
# tiers, arms, the per-unit ledger, scoped escalation, reviewer choice, the
# pace governor and the report with its pre-registered decision rules.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

PILOT="$ROOT/bin/fm-pilot.py"
TMP_ROOT=$(fm_test_tmproot fm-pilot)
NOW=2026-12-09T21:20:00Z

new_home() {  # <name> -> home path with config/ and data/
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/config" "$home/data"
  printf '%s\n' "$home"
}

pilot() {  # <home> <args...>
  local home=$1
  shift
  FM_HOME="$home" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" \
    FM_PILOT_NOW="${FM_TEST_NOW:-$NOW}" python3 -I "$PILOT" "$@"
}

# The example pilot matrix of docs/examples/crew-dispatch-pilot.json, with the
# enabled providers replaced by $1 (a JSON list).
write_pilot_matrix() {  # <home> <providers-json>
  jq --argjson providers "$2" '.providers = $providers' "$ROOT/docs/examples/crew-dispatch-pilot.json" \
    > "$1/config/crew-dispatch.json" || fail "cannot write the pilot matrix"
}

test_legacy_matrix_is_returned_verbatim() {
  local home out
  home=$(new_home legacy)
  printf '%s\n' '{"rules":[{"when":"x","category":"standard","use":{"harness":"codex","model":"m"}}],  "default":{"harness":"claude"}}' \
    > "$home/config/crew-dispatch.json"
  out=$(pilot "$home" matrix) || fail "legacy matrix failed"
  assert_equals "$out" "$(cat "$home/config/crew-dispatch.json")" "a matrix without pilot keys must be returned byte for byte"
  out=$(pilot "$home" assign unit-a 2>&1) && fail "assign must refuse without a pilot block"
  assert_contains "$out" 'no pilot block' "assign refusal must name the missing pilot block"
  pass "a matrix without tiers or pilot dispatches exactly as before"
}

test_tiers_resolve_for_every_provider_setup() {
  local home out
  home=$(new_home tiers)
  write_pilot_matrix "$home" '["codex"]'
  out=$(pilot "$home" matrix --arm control) || fail "codex-only matrix failed"
  assert_equals "$(jq -c '.rules[] | select(.category == "standard") | .use | [.provider, .harness, .model, .effort]' <<< "$out")" \
    '["codex","codex","gpt-6.2-sol","medium"]' "codex-only medium tier"
  assert_equals "$(jq -r '.rules[] | select(.category == "standard") | .use | type' <<< "$out")" object \
    "a single provider must expand to one profile object"
  write_pilot_matrix "$home" '["claude"]'
  out=$(pilot "$home" matrix --arm control) || fail "claude-only matrix failed"
  assert_equals "$(jq -c '.rules[] | select(.category == "hard") | .use | [.provider, .model]' <<< "$out")" \
    '["claude","claude-opus-5-5"]' "claude-only strong tier"
  write_pilot_matrix "$home" '["codex","claude"]'
  out=$(pilot "$home" matrix --arm control) || fail "mixed matrix failed"
  assert_equals "$(jq -c '[.rules[] | select(.category == "simple") | .use[] | .model]' <<< "$out")" \
    '["gpt-6-luna","claude-haiku-5-5"]' "mixed workers expand to every enabled provider in order"
  assert_equals "$(jq -c '[.default[] | .provider]' <<< "$out")" '["codex","claude"]' "the default expands too"
  assert_equals "$(jq -r 'has("tiers") or has("pilot") or has("providers")' <<< "$out")" false \
    "the effective matrix must not carry the pilot keys"
  # The primary's family plays no part: the same matrix resolves the same way
  # whichever harness runs the home.
  assert_equals "$(FM_PRIMARY_HARNESS=codex pilot "$home" matrix --arm control)" "$out" "matrix must not depend on the primary"
  write_pilot_matrix "$home" '["gemini"]'
  out=$(pilot "$home" matrix --arm control 2>&1) && fail "an enabled provider without a tier table must be refused"
  assert_contains "$out" 'gemini' "the refusal must name the provider"
  pass "tiers resolve in codex-only, claude-only and mixed setups, independent of the primary"
}

test_treatment_arm_overlays_scoped_and_narrow_hard() {
  local home control treatment
  home=$(new_home treatment)
  write_pilot_matrix "$home" '["codex"]'
  control=$(pilot "$home" matrix --arm control) || fail "control matrix failed"
  treatment=$(pilot "$home" matrix --arm treatment) || fail "treatment matrix failed"
  assert_equals "$(jq '[.rules[] | select(.category == "scoped")] | length' <<< "$control")" 0 "control has no scoped class"
  assert_equals "$(jq -c '.rules[] | select(.category == "scoped") | .use | [.model, .effort]' <<< "$treatment")" \
    '["gpt-6-luna","high"]' "treatment scoped uses the cheap tier"
  assert_equals "$(jq '[.rules[] | select(.category == "hard")] | length' <<< "$treatment")" 1 "hard is replaced, not duplicated"
  assert_contains "$(jq -r '.rules[] | select(.category == "hard") | .when' <<< "$treatment")" 'locks' "treatment hard is the narrowed class"
  assert_not_contains "$(jq -r '.rules[] | select(.category == "hard") | .when' <<< "$treatment")" 'cross-cutting' \
    "treatment hard drops the broad control wording"
  pass "the treatment arm adds scoped and narrows hard over the control matrix"
}

test_arms_alternate_and_stick() {
  local home out
  home=$(new_home arms)
  write_pilot_matrix "$home" '["codex"]'
  assert_equals "$(pilot "$home" assign u1)" control "the first unit goes to control"
  assert_equals "$(pilot "$home" assign u2)" treatment "the second unit alternates"
  assert_equals "$(pilot "$home" assign u3)" control "the third unit alternates back"
  assert_equals "$(pilot "$home" assign u4 --arm treatment)" treatment "an explicit arm is honored"
  assert_equals "$(pilot "$home" assign u5 --work self-repair)" control "ties break against the last assigned arm"
  assert_equals "$(pilot "$home" assign u1)" control "a unit keeps its first arm"
  out=$(pilot "$home" assign u1 --arm treatment 2>&1); expect_code 2 $? "switching a unit's arm must be refused"
  assert_contains "$out" 'already in the control arm' "the refusal names the kept arm"
  assert_equals "$(pilot "$home" arm-of u2)" treatment "arm-of reads the ledger"
  pilot "$home" arm-of nobody >/dev/null; expect_code 1 $? "an unassigned unit has no arm"
  assert_equals "$(jq -r 'select(.unit == "u5") | .work' "$home/data/pilot/units.jsonl")" self-repair "the work kind is recorded"
  pass "arms alternate per unit, honor explicit choices and never move a unit"
}

test_scoped_unit_needs_its_plan_sections() {
  local home brief out
  home=$(new_home scoped)
  brief="$home/brief.md"
  printf '%s\n' '# Task' '## Failing tests' '{FAILING_TESTS}' '' '## Files' '{FILES}' '' '## Done criterion' '{DONE_CRITERION}' > "$brief"
  out=$(pilot "$home" check-unit "$brief" 2>&1); expect_code 1 $? "placeholders must be refused"
  assert_contains "$out" '## Files (empty or a placeholder)' "the refusal names each missing section"
  printf '%s\n' '# Task' '## Failing tests' 'tests/x.test.sh::case_a' '' '## Files' 'bin/x.sh' '' '## Done criterion' 'case_a passes' > "$brief"
  pilot "$home" check-unit "$brief" || fail "a filled scoped brief must pass"
  pass "a scoped unit launches only with failing tests, files and a done criterion"
}

test_escalation_chain_writes_a_fresh_note() {
  local home log out note
  home=$(new_home escalate)
  write_pilot_matrix "$home" '["codex"]'
  pilot "$home" assign unit-s --arm treatment >/dev/null
  mkdir -p "$home/data/unit-s"
  printf '%s\n' '# Task' '## Files' 'bin/a.sh' 'tests/a.test.sh' '' '## Done criterion' 'green' > "$home/data/unit-s/brief.md"
  log="$home/failure.log"
  seq 1 100 | sed 's/^/failure line /' > "$log"
  pilot "$home" record-launch unit-s --harness codex --model gpt-6-luna --effort high --category scoped
  out=$(pilot "$home" escalate unit-s --failure-log "$log" --tried 'ran the focal test twice') || fail "first escalation failed"
  assert_contains "$out" 'next: --harness codex --model gpt-6-luna --effort xhigh' "first step retries one effort higher on the same model"
  assert_contains "$out" 'bin/fm-control.sh unit-s relaunch --harness codex --model gpt-6-luna --effort xhigh --note-file' \
    "escalation relaunches through fm-control in a fresh session"
  note="$home/data/unit-s/escalation-1.md"
  assert_grep 'fresh session' "$note" "the note forbids the old transcript"
  assert_grep "$home/data/unit-s/brief.md" "$note" "the note points at the brief"
  assert_grep 'tests/a.test.sh' "$note" "the note carries the file list"
  assert_grep 'ran the focal test twice' "$note" "the note carries what was tried"
  assert_grep 'failure line 21' "$note" "the note keeps the last 80 failure lines"
  assert_no_grep 'failure line 20' "$note" "the note drops older failure lines"
  pilot "$home" record-launch unit-s --harness codex --model gpt-6-luna --effort xhigh --category scoped --launch-kind relaunch
  out=$(pilot "$home" escalate unit-s --failure-log "$log" --tried 'retry at xhigh') || fail "second escalation failed"
  assert_contains "$out" 'next: --harness codex --model gpt-6.2-sol --effort high' "second step goes to the strong tier of the same provider"
  pilot "$home" record-launch unit-s --harness codex --model gpt-6.2-sol --effort high --category scoped --launch-kind relaunch
  pilot "$home" escalate unit-s --failure-log "$log" --tried 'strong tier' >/dev/null 2>&1; expect_code 3 $? "the chain ends after the strong tier"
  # A unit already at the effort ceiling skips the retry.
  pilot "$home" assign unit-t --arm treatment >/dev/null
  pilot "$home" record-launch unit-t --harness codex --model gpt-6-luna --effort xhigh --category scoped
  out=$(pilot "$home" escalate unit-t --failure-log "$log" --tried 'x') || fail "ceiling escalation failed"
  assert_contains "$out" 'gpt-6.2-sol' "at the effort ceiling the chain goes straight to the strong tier"
  pass "scoped escalation retries once higher, then the strong tier, each with a short fresh-session note"
}

test_reviewer_is_another_model_and_family() {
  local home out
  home=$(new_home reviewer)
  write_pilot_matrix "$home" '["codex","claude"]'
  pilot "$home" assign r1 --arm treatment >/dev/null
  pilot "$home" record-launch r1 --harness codex --model gpt-6-luna --effort high --category scoped
  out=$(pilot "$home" reviewer r1) || fail "mixed reviewer failed"
  assert_contains "$out" 'reviewer: --harness claude --model claude-sonnet-5-5' "two providers: the reviewer comes from the other family at the scoped review tier"
  pilot "$home" review r1 --round 1 --harness codex --model gpt-6.2-sol --verdict approve >/dev/null 2>&1
  expect_code 2 $? "a same-family reviewer must be refused when two providers are enabled"
  pilot "$home" review r1 --round 1 --harness claude --model claude-sonnet-5-5 --verdict changes --findings 3 --confirmed 2 --single-source 1 --single-source-tested 1 ||
    fail "a valid first round must be recorded"
  pilot "$home" review r1 --round 3 --harness claude --model claude-sonnet-5-5 --verdict approve >/dev/null 2>&1
  expect_code 3 $? "a third round must be refused"
  write_pilot_matrix "$home" '["codex"]'
  pilot "$home" assign r2 --arm treatment >/dev/null
  pilot "$home" record-launch r2 --harness codex --model gpt-6.2-sol --effort high --category hard
  out=$(pilot "$home" reviewer r2) || fail "single-provider reviewer failed"
  assert_contains "$out" 'provider=codex' "one provider: the reviewer stays in that family"
  assert_not_contains "$out" 'gpt-6.2-sol' "one provider: the reviewer is still a different model"
  pilot "$home" review r2 --round 1 --harness codex --model gpt-6.2-sol --verdict approve >/dev/null 2>&1
  expect_code 2 $? "the author's own model must be refused as reviewer"
  pass "review uses a different model, another family when two are enabled, at most two rounds"
}

# A quota-axi snapshot with one provider row; $3 is "null" for no credits.
write_snapshot() {  # <file> <provider> <weekly-percent> <credits> [reset]
  jq -n --arg p "$2" --argjson pct "$3" --argjson credits "$4" --arg reset "${5:-2026-12-16T12:00:00Z}" '
    {schemaVersion: 5, providers: [{provider: $p, state: {status: "fresh", stale: false},
      windows: [{id: "weekly", kind: "weekly", percentRemaining: $pct, resetsAt: $reset}],
      credits: (if $credits == null then null else {remaining: $credits} end)}]}' > "$1"
}

pace_field() {  # <output> <key>
  sed -n "s/^$2: //p" <<< "$1" | head -n 1
}

test_pace_governor_allowance_and_floor() {
  local home snap out rc
  home=$(new_home pace-allowance)
  write_pilot_matrix "$home" '["claude"]'
  snap="$home/snap.json"
  # First reading of the reset-anchored day (12:00Z) sets the baseline.
  write_snapshot "$snap" claude 100 null
  FM_TEST_NOW=2026-12-09T12:30:00Z pilot "$home" pace --provider claude --arm control --effort high --snapshot "$snap" >/dev/null ||
    fail "baseline reading failed"
  write_snapshot "$snap" claude 95 null
  out=$(pilot "$home" pace --provider claude --arm control --effort high --snapshot "$snap") || fail "within-pace launch failed"
  assert_equals "$(pace_field "$out" verdict)" launch "5 points spent of a ~10 point day is within pace"
  assert_equals "$(pace_field "$out" mode)" allowance "above the floor the weekly allowance pays"
  assert_equals "$(pace_field "$out" floor_percent)" 25.0 "the claude floor is 25%"
  write_snapshot "$snap" claude 88 null
  out=$(pilot "$home" pace --provider claude --arm control --effort high --snapshot "$snap") || fail "lower-effort verdict exited nonzero"
  assert_equals "$(pace_field "$out" verdict)" lower-effort "slightly over pace lowers the effort first"
  assert_equals "$(pace_field "$out" effort)" medium "one effort step down"
  write_snapshot "$snap" claude 70 null
  out=$(pilot "$home" pace --provider claude --arm control --work self-repair --effort high --snapshot "$snap"); rc=$?
  expect_code 75 "$rc" "well over pace defers self-repair"
  assert_equals "$(pace_field "$out" verdict)" defer "self-repair waits behind plan points"
  out=$(pilot "$home" pace --provider claude --arm control --work plan --effort high --snapshot "$snap") || fail "a plan point must still launch"
  assert_equals "$(pace_field "$out" verdict)" lower-effort "a plan point launches at lower effort, never cut"
  write_snapshot "$snap" claude 25 null
  out=$(pilot "$home" pace --provider claude --arm control --effort high --snapshot "$snap"); rc=$?
  expect_code 75 "$rc" "the captain's 25% floor stops new claude launches"
  assert_equals "$(pace_field "$out" mode)" floor "the stop names the floor"
  : > "$home/empty.json"
  out=$(pilot "$home" pace --provider claude --arm control --effort high --snapshot "$home/empty.json") || fail "unknown meter must be neutral"
  assert_equals "$(pace_field "$out" verdict)" launch "an unknown meter launches"
  [ -s "$home/data/pilot/meter.jsonl" ] || fail "readings must be kept in the meter ledger"
  pass "the governor paces the weekly allowance above the floor, lowers effort first, defers self-repair and keeps the floor"
}

test_pace_governor_credits_pay_only_treatment() {
  local home snap out rc
  home=$(new_home pace-credits)
  write_pilot_matrix "$home" '["codex"]'
  snap="$home/snap.json"
  write_snapshot "$snap" codex 0 27055.9 2026-12-15T14:09:07Z
  out=$(pilot "$home" pace --provider codex --arm control --effort high --snapshot "$snap"); rc=$?
  expect_code 75 "$rc" "credits must not pay the control arm"
  assert_contains "$out" 'pay only the treatment arm' "the stop names the paying arm"
  out=$(pilot "$home" pace --provider codex --arm treatment --effort high --snapshot "$snap") || fail "treatment must launch on credits"
  assert_equals "$(pace_field "$out" mode)" credits "below the weekly allowance credits pay"
  assert_equals "$(pace_field "$out" credits_reserve)" 13556.0 "the reserve keeps start minus the 13,500 cap"
  assert_equals "$(pace_field "$out" available)" 13499.9 "available credits are capped at about 13,500"
  write_snapshot "$snap" codex 0 13000 2026-12-15T14:09:07Z
  out=$(pilot "$home" pace --provider codex --arm treatment --effort high --snapshot "$snap"); rc=$?
  expect_code 75 "$rc" "spending past the cap stops"
  write_snapshot "$snap" codex 0 20000 2026-12-15T14:09:07Z
  out=$(FM_TEST_NOW=2026-12-15T15:00:00Z pilot "$home" pace --provider codex --arm treatment --effort high --snapshot "$snap"); rc=$?
  expect_code 75 "$rc" "credits stop paying after the reset date"
  pass "additional Codex credits pay only the treatment arm, capped, until the reset"
}

test_report_shows_units_and_decision_rules() {
  local home out
  home=$(new_home report)
  write_pilot_matrix "$home" '["codex","claude"]'
  pilot "$home" assign a1 >/dev/null
  pilot "$home" record-launch a1 --harness codex --model gpt-6.2-sol --effort medium --category standard
  pilot "$home" event a1 rework --reason 'review found a gap'
  pilot "$home" event a1 accept
  mkdir -p "$home/data/a1"
  printf '%s\n' '{"by":[{"usd":1.5,"tokens":1000,"usd_known":true}]}' > "$home/data/a1/usage.json"
  out=$(pilot "$home" report) || fail "report failed"
  assert_contains "$out" $'a1\tcontrol\tplan\tstandard\tcodex\tgpt-6.2-sol\tmedium\t1.5\t1000\t0\t0\t1\t0\tTrue' \
    "each unit shows arm, provider, model, effort, usage, rounds, escalations and rework"
  assert_contains "$out" 'decision adopt: undecided - need at least 40 accepted units per arm' "the decision waits for 40 per arm"
  pilot "$home" event nobody accept >/dev/null 2>&1; expect_code 2 $? "events need a pilot unit"
  # 40 accepted units per arm: treatment at half the cost, equal defects, and
  # 40% of its scoped units escalated to the strong tier.
  python3 - "$home/data" <<'PY'
import json, pathlib, sys
data = pathlib.Path(sys.argv[1])
ledger = data / 'pilot' / 'units.jsonl'
lines = []
for arm, usd in (('control', 2.0), ('treatment', 1.0)):
    for i in range(40):
        unit = f'{arm}-{i}'
        lines.append({'unit': unit, 'event': 'assign', 'arm': arm, 'work': 'plan'})
        lines.append({'unit': unit, 'event': 'launch', 'arm': arm, 'provider': 'codex', 'model': 'm', 'effort': 'high',
                      'category': 'scoped' if arm == 'treatment' else 'standard'})
        if arm == 'treatment' and i < 16:
            lines.append({'unit': unit, 'event': 'escalate', 'kind': 'strong-tier'})
        if i < 2:
            lines.append({'unit': unit, 'event': 'defect'})
        lines.append({'unit': unit, 'event': 'accept'})
        (data / unit).mkdir(parents=True, exist_ok=True)
        (data / unit / 'usage.json').write_text(json.dumps({'by': [{'usd': usd, 'tokens': 10, 'usd_known': True}]}))
ledger.write_text(''.join(json.dumps(l) + '\n' for l in lines))
PY
  out=$(pilot "$home" report --json) || fail "json report failed"
  assert_equals "$(jq -r '.decisions[0]' <<< "$out")" 'adopt: yes' "half the cost per accepted unit with equal defects adopts"
  assert_contains "$(jq -r '.decisions[]' <<< "$out")" 'restrict the cheap tier' "over 30% scoped strong escalations restricts the cheap tier"
  assert_equals "$(jq -r '.arms.treatment.usd_per_accepted' <<< "$out")" 1.0 "cost per accepted unit per arm"
  python3 - "$home/data" <<'PY'
import json, pathlib, sys
data = pathlib.Path(sys.argv[1])
row = dict(harness='codex', model='unpriced-fixture', effort='high', usd=0, tokens=22, output_tokens=2,
           usd_known=False, price_unknown=['missing-price'], sessions=1)
session = dict(harness='codex', session_id='one', by=[row],
               closing_credits=dict(thread_id='one', observed_at='2026-01-01T00:00:00Z', micros=2500000))
(data / 'treatment-0/usage.json').write_text(json.dumps(dict(by=[row], sessions=[session])))
review = data / 'linked-review'
review.mkdir()
(review / 'usage.json').write_text(json.dumps(dict(by=[row], sessions=[session,
    dict(harness='codex', session_id='two', by=[row])])))
with (data / 'pilot/units.jsonl').open('a') as ledger:
    ledger.write(json.dumps(dict(unit='treatment-0', event='review', review_task='linked-review')) + '\n')
PY
  out=$(pilot "$home" report --json) || fail "partial pilot report failed"
  jq -e '.units[] | select(.unit=="treatment-0") |
    .tokens == 44 and .usage_complete == false and .unpriced_models == ["unpriced-fixture"]
    and .credits.observed == 2.5 and .credits.observed_sessions == 1 and .credits.total_sessions == 2
    and .credits.complete == false' <<< "$out" >/dev/null || fail "review usage lost credit or pricing coverage"
  jq -e '.arms.treatment.usd_per_accepted == null and (.decisions[0] | contains("data incomplete"))' \
    <<< "$out" >/dev/null || fail "partial prices cannot justify adopting a cheaper arm"
  out=$(pilot "$home" report) || fail "partial text report failed"
  assert_contains "$out" 'unpriced-fixture' "report names unpriced models"
  assert_contains "$out" '2.5 (1/2, partial)' "visible client credits include session coverage"
  pass "the report shows per-unit metrics and applies the pre-registered decision rules"
}

test_dispatch_readers_use_the_brief_arm() {
  local home brief minimal out command_name
  home=$(new_home readers)
  brief="$home/brief.md"
  minimal="$TMP_ROOT/minimal-bin"
  mkdir -p "$minimal"
  for command_name in bash jq; do ln -sf "$(command -v "$command_name")" "$minimal/$command_name"; done
  printf '%s\n' '{"rules":[{"category":"standard","use":{"harness":"codex","model":"m"}}]}' > "$home/config/crew-dispatch.json"
  printf 'Dispatch category: standard\n' > "$brief"
  out=$(PATH="$minimal" bash -c '. "$1/bin/fm-dispatch-matrix-lib.sh"; fm_dispatch_matrix "$2" "$(fm_brief_dispatch_arm "$3")"' _ "$ROOT" "$home/config" "$brief") ||
    fail "a legacy matrix must pass through with bash and jq only"
  assert_equals "$out" "$(cat "$home/config/crew-dispatch.json")" "legacy passthrough is verbatim without python3 or sed"
  printf '%s\n' '{not json' > "$home/config/crew-dispatch.json"
  out=$(PATH="$minimal" bash -c '. "$1/bin/fm-dispatch-matrix-lib.sh"; fm_dispatch_matrix "$2" ""' _ "$ROOT" "$home/config") ||
    fail "a malformed matrix must reach the consumer's own validation"
  assert_equals "$out" '{not json' "a malformed matrix passes through untouched"
  write_pilot_matrix "$home" '["claude"]'
  printf 'Dispatch category: scoped\n\nDispatch arm:  treatment\n' > "$brief"
  out=$(bash -c '. "$1/bin/fm-dispatch-wait-lib.sh"; . "$1/bin/fm-dispatch-matrix-lib.sh"
    raw=listed; fm_dispatch_profile_listed "$2/crew-dispatch.json" scoped claude claude-haiku-5-5 medium || raw=missing
    arm=$(fm_brief_dispatch_arm "$3")
    eff=listed; fm_dispatch_profile_listed <(fm_dispatch_matrix "$2" "$arm") scoped claude claude-haiku-5-5 medium || eff=missing
    printf "%s %s %s\n" "$arm" "$raw" "$eff"' _ "$ROOT" "$home/config" "$brief") || fail "profile listing check failed"
  assert_equals "$out" 'treatment missing listed' \
    "a treatment scoped profile is listed only in the arm's effective matrix, so a replay keeps it"
  pass "dispatch readers read the brief's arm matrix, and a legacy matrix needs only bash and jq"
}

test_legacy_matrix_is_returned_verbatim
test_tiers_resolve_for_every_provider_setup
test_treatment_arm_overlays_scoped_and_narrow_hard
test_arms_alternate_and_stick
test_scoped_unit_needs_its_plan_sections
test_escalation_chain_writes_a_fresh_note
test_reviewer_is_another_model_and_family
test_pace_governor_allowance_and_floor
test_pace_governor_credits_pay_only_treatment
test_report_shows_units_and_decision_rules
test_dispatch_readers_use_the_brief_arm
echo "# all fm-pilot tests passed"
