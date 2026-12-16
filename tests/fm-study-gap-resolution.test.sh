#!/usr/bin/env bash
# Acceptance and owner-side resolution in a disposable authoritative backlog.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-dod-lib.sh"
home=$(fm_test_tmproot fm-study-gaps)
data="$home/data"
export FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$data"
mkdir -p "$home"/{state,config,projects} "$data"/{owner,study,other}
fm_test_tasks_toml "$home/.tasks.toml"
cat > "$data/backlog.md" <<'BACKLOG'
## In flight
- [ ] study - First study (kind: scout) (since 2026-06-01)
- [ ] other - Independent study (kind: scout) (since 2026-06-01)
- [ ] owner - Implementation (kind: ship) (since 2026-06-01)

## Queued

## Done
BACKLOG
for task in study other owner; do
  text='Verify both platforms.'
  [ "$task" != owner ] || text='Deliver portable controls.'
  cat > "$data/$task/brief.md" <<BRIEF
# Task
## Captain's intent
$text

## Captain's requirements
1. $text
BRIEF
done
cat > "$data/study/acceptance.json" <<'JSON'
{"requirements":[{"text":"Verify both platforms.","status":"open-in-owner","owner":"owner","evidence":"Linux report"}]}
JSON
cp "$data/study/acceptance.json" "$data/other/acceptance.json"
cp "$data/study/acceptance.json" "$home/child"
owner="$data/owner/acceptance.json"
cat > "$home/unresolved" <<'JSON'
{"retained":{"id":3},"requirements":[{"text":"Deliver portable controls.","status":"fulfilled",
"evidence":"Installation verified","study_gaps":[{"task":"study","text":"Verify both platforms."},
{"task":"other","text":"Verify both platforms."}]}]}
JSON
gate() {
  fm_dod_accept_requirements "$data/$1/brief.md" "$data/$1/acceptance.json" "${2:-scout}"
}
resolve() {
  bash "$ROOT/bin/fm-resolve-study-gap.sh" owner "$1" 1 --evidence "$2"
}
refuse() {
  if "$@" > "$home/refusal" 2>&1; then fail "unexpected acceptance: $*"; fi
}
refusal_stands() (
  # shellcheck source=/dev/null
  . "$ROOT/bin/fm-watch.sh"
  worker_close_refusal_stands "$1" "$FM_STATE_OVERRIDE/.worker-close-$1" 301
)

test_missing_study_heading() (
  local source kind
  # shellcheck source=/dev/null
  . "$ROOT/bin/fm-backlog-transition-lib.sh"
  mkdir -p "$data/legacy"
  for source in "$home/child" "$home/unresolved"; do
    kind=scout
    [ "$source" != "$home/unresolved" ] || kind=ship
    cp "$source" "$data/legacy/acceptance.json"
    sed 's/^# Task$/# Assignment/' "$data/study/brief.md" > "$data/legacy/brief.md"
    for heading in renamed missing; do
      [ "$heading" = renamed ] || rm "$data/legacy/brief.md"
      refuse gate legacy "$kind"
      if fm_backlog_check_close_requirements "$data" legacy in_flight "$kind"; then
        fail "a $heading heading bypassed the backlog check for $kind"
      fi
      assert_contains "$FM_BACKLOG_TRANSITION_ERROR" 'study gaps require' 'missing study contract was not explained'
    done
  done
  printf '# Assignment\nHistorical report\n' > "$data/legacy/brief.md"
  printf '%s\n' '{"notes":"The words open-in-owner and study_gaps are examples."}' > "$data/legacy/acceptance.json"
  gate legacy || fail 'legacy prose was treated as a structured gap'
  fm_backlog_check_close_requirements "$data" legacy in_flight scout || fail 'legacy acceptance was blocked'
  rm "$data/legacy/acceptance.json"
  gate legacy || fail 'ordinary legacy scout was blocked'
  fm_backlog_check_close_requirements "$data" legacy in_flight scout || fail 'ordinary legacy close was blocked'
  pass 'a missing Task heading cannot hide either side of a study link, and plain legacy records still pass'
)
test_missing_study_heading || exit 1

# The same words in two studies must never credit the wrong child.
jq '.requirements[0].study_gaps[0] += {status:"resolved",evidence:"Device report A"}' \
  "$home/unresolved" > "$owner"
gate study || fail 'a fulfilled owner with proof for the exact gap kept the scout open'
refuse gate other
refuse gate owner ship
pass 'a fulfilled owner accepts only the individually proven study gap'

for task in study other; do
  touch -t 202001010000 "$data/$task"
  printf 'refused\n' > "$FM_STATE_OVERRIDE/.worker-close-$task"
  touch -t 202001020000 "$FM_STATE_OVERRIDE/.worker-close-$task"
done
cp "$home/unresolved" "$owner"
refusal_stands study || fail 'the owner row alone invalidated the scout refusal'
refuse gate study
refuse resolve study '   '
refuse bash "$ROOT/bin/fm-resolve-study-gap.sh" other study 1 --evidence 'Wrong owner'
refuse bash "$ROOT/bin/fm-resolve-study-gap.sh" owner study 2 --evidence 'Wrong requirement'
cmp -s "$owner" "$home/unresolved" || fail 'invalid evidence changed the owner'
resolve study 'Device report A' || fail 'could not resolve the exact study gap'
refusal_stands study && fail 'a new proof did not invalidate the scout refusal'
refusal_stands other || fail 'the new proof invalidated an unrelated refusal'
assert_grep 'refused' "$FM_STATE_OVERRIDE/.worker-close-study" 'resolution removed a refusal directly'
jq -e --slurpfile before "$home/unresolved" '
  . == ($before[0] | .requirements[0].study_gaps[0] += {status:"resolved",evidence:"Device report A"})' "$owner" >/dev/null ||
  fail 'resolution changed unrelated owner evidence'
cmp -s "$home/child" "$data/study/acceptance.json" || fail 'resolution rewrote the child'
cp "$owner" "$home/resolved"
touch -t 202001010000 "$data/study"
resolve study 'Device report A' || fail 'identical resolution did not converge'
refusal_stands study || fail 'an identical proof invalidated another review'
refuse resolve study 'conflicting evidence'
cmp -s "$owner" "$home/resolved" || fail 'an existing resolution was overwritten'
pass 'explicit resolution preserves the child, siblings and existing proof'

for mutation in \
  '.requirements[0].study_gaps += [.requirements[0].study_gaps[0]]' \
  '.requirements += [.requirements[0]]' \
  '.requirements[0].study_gaps[0].task = "other"' \
  '.requirements[0].study_gaps[0].text = "Different request."' \
  '.requirements[0].study_gaps[0].evidence = " "' \
  '.requirements[0].study_gaps[0].status = "unknown"' \
  '.requirements[0].study_gaps = {}' \
  '.requirements[0].text = "Unrelated owner requirement."' \
  '.requirements[0].evidence = null'; do
  jq "$mutation" "$home/resolved" > "$owner"
  cp "$owner" "$home/bad"
  refuse gate study
  refuse resolve study 'Device report A'
  cmp -s "$home/bad" "$owner" || fail "invalid link was rewritten: $mutation"
done
rm "$owner"
ln -s "$home/resolved" "$owner"
refuse gate study
refuse resolve study 'Device report A'
[ -L "$owner" ] || fail 'resolution replaced a symlink'
rm "$owner"
pass 'ambiguous, malformed, stale and foreign links fail closed'

jq '.requirements[0].status = "open"' "$home/unresolved" > "$owner"
gate study || fail 'a live open owner link was lost'
refuse resolve study 'Too early'
cp "$home/resolved" "$owner"
resolve other 'Device report B' || fail 'could not resolve the second study'
gate owner ship || fail 'an owner with every gap resolved remained blocked'
bash "$ROOT/bin/fm-tasks-axi.sh" "done" owner >/dev/null || fail 'owner could not close with explicit verification'
gate study || fail 'closing the verified owner invalidated the completed proof'
real_tasks=$(command -v tasks-axi) || fail 'cannot locate the test backlog reader'
mkdir "$home/probe"
cat > "$home/probe/tasks-axi" <<'SH'
#!/bin/sh
if [ "${1:-}:${2:-}" = show:owner ]; then
  printf 'read\n' >> "$FM_HOME/reads"
  if [ "${FM_TEST_READER_DOWN:-0}" = 1 ] || [ ! -e "$FM_HOME/failed-once" ]; then
    touch "$FM_HOME/failed-once"
    exit 1
  fi
fi
exec "$FM_TEST_REAL_TASKS" "$@"
SH
chmod +x "$home/probe/tasks-axi"
PATH="$home/probe:$PATH" FM_TEST_REAL_TASKS="$real_tasks" gate other ||
  fail 'the sibling could not verify its owner after a transient read failure'
[ "$(wc -l < "$home/reads")" -eq 2 ] || fail 'the transient probe did not recover on the second read'
: > "$home/reads"
PATH="$home/probe:$PATH" FM_TEST_REAL_TASKS="$real_tasks" FM_TEST_READER_DOWN=1 refuse gate other
[ "$(wc -l < "$home/reads")" -eq 2 ] || fail 'unavailable backlog was retried without a bound'
assert_grep 'backlog read failed' "$home/refusal" 'a failed probe was reported as missing evidence'
cp "$home/unresolved" "$owner"
refuse gate study
jq '.requirements[0].status = "open"' "$home/unresolved" > "$owner"
refuse gate study
pass 'only resolved links survive owner completion'
