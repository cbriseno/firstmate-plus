#!/usr/bin/env bash
# Ready, briefed ship work launches by itself when lanes are free: the watcher
# runs bin/fm-autodispatch.sh, which resolves the spawn from the brief, the
# registry and the dispatch rules, and leaves everything else to the primary.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-autodispatch)
export NODE_NO_WARNINGS=1
# The fixture's lane capacity is independent of test runs queued on this host.
export FM_TEST_LOCK_DIR="$TMP_ROOT/test-locks"
mkdir -p "$FM_TEST_LOCK_DIR"

# A home whose bin/ is a copy with fm-spawn.sh replaced by a recorder.
make_home() {
  local dir=$1 home="$1/home" id
  mkdir -p "$home/data" "$home/config" "$home/state" "$dir/proj/.git" "$dir/fakebin"
  cp -R "$ROOT/bin" "$dir/bin"
  cat > "$dir/bin/fm-spawn.sh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$dir/spawn.log"
case "\$1" in fail-*) echo 'error: boom' >&2; exit 1 ;; esac
exit 0
SH
  chmod +x "$dir/bin/fm-spawn.sh"
  printf 'backend = "markdown"\n[markdown]\npath = "data/backlog.md"\n' > "$home/.tasks.toml"
  printf '# Tasks\n\n## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  printf '2\nmax-load1 1000\n' > "$home/config/lane-capacity"
  printf '%s\n' "- demo [local-only +yolo] - Fixture project at $dir/proj (added 2026-01-01)" > "$home/data/projects.md"
  cat > "$home/config/crew-dispatch.json" <<'J'
{"rules":[{"when":"std","category":"standard","use":{"harness":"claude","model":"m1","effort":"medium"}},
          {"when":"pick","category":"either","use":[{"harness":"claude","model":"a"},{"harness":"codex","model":"b"}]}]}
J
  for id in good fail-one held plain either no-effort chosen-effort chosen-model; do
    [ "${2:-}" != only-good ] || [ "$id" = good ] || continue
    FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" add "$id" "$id work" --repo demo >/dev/null 2>&1 || fail "fixture: add $id"
    mkdir -p "$home/data/$id"
    {
      printf '# Task\n## Captain'"'"'s intent\nx\n## Firstmate spec\ny\n'
      if [ "$id" = plain ]; then printf 'Dispatch category: standard\n'; continue; fi
      case "$id" in either) category=either ;; no-effort|chosen-effort) category=without-effort ;; chosen-model) category=without-model ;; *) category=standard ;; esac
      printf 'Dispatch category: %s\n' "$category"
      [ "$id" != chosen-effort ] || printf 'Dispatch effort: low\n'
      [ "$id" != chosen-model ] || printf 'Dispatch model: m3\n'
      printf 'Delivery contract: mode=local-only\nShip branch: fm/%s\n' "$id"
    } > "$home/data/$id/brief.md"
  done
  jq '.rules += [{"when":"simple","category":"without-effort","use":{"harness":"codex","model":"m2"}},{"when":"model","category":"without-model","use":{"harness":"codex","effort":"medium"}}]' "$home/config/crew-dispatch.json" > "$home/config/crew-dispatch.next"
  mv "$home/config/crew-dispatch.next" "$home/config/crew-dispatch.json"
  if [ "${2:-}" != only-good ]; then
    FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" hold held --kind external --reason waiting >/dev/null 2>&1 || fail "fixture: hold"
  fi
}

test_autodispatch_resolves_the_spawn() {
  local dir=$TMP_ROOT/unit home rc
  mkdir -p "$dir"; make_home "$dir"; home="$dir/home"
  FM_HOME="$home" bash "$dir/bin/fm-autodispatch.sh" good >/dev/null 2>&1 || fail "good ready task was not launched"
  grep -Fx "good $dir/proj --mode local-only --yolo on --harness claude --model m1 --effort medium" "$dir/spawn.log" >/dev/null \
    || fail "wrong spawn arguments: $(cat "$dir/spawn.log")"
  for id in plain either no-effort; do
    rc=0; FM_HOME="$home" bash "$dir/bin/fm-autodispatch.sh" "$id" >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 3 ] || fail "$id must be left to the primary (exit $rc)"
  done
  [ "$(wc -l < "$dir/spawn.log")" -eq 1 ] || fail "a non-launchable task reached the spawn"
  FM_HOME="$home" bash "$dir/bin/fm-autodispatch.sh" chosen-effort >/dev/null 2>&1 || fail "recorded effort was not dispatched"
  grep -Fx "chosen-effort $dir/proj --mode local-only --yolo on --harness codex --model m2 --effort low" "$dir/spawn.log" >/dev/null || fail "recorded effort was not passed to spawn"
  FM_HOME="$home" bash "$dir/bin/fm-autodispatch.sh" chosen-model >/dev/null 2>&1 || fail 'recorded model was not dispatched'
  grep -Fx "chosen-model $dir/proj --mode local-only --yolo on --harness codex --model m3 --effort medium" "$dir/spawn.log" >/dev/null || fail 'recorded model was not passed to spawn'
  mv "$home/config/crew-dispatch.json" "$home/config/crew-dispatch.saved"
  rc=0; FM_HOME="$home" bash "$dir/bin/fm-autodispatch.sh" good >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 3 ] || fail "a missing dispatch profile must be left to the primary (exit $rc)"
  printf 'Dispatch harness: codex\nDispatch model: m2\nDispatch effort: low\n' >> "$home/data/good/brief.md"
  FM_HOME="$home" bash "$dir/bin/fm-autodispatch.sh" good >/dev/null 2>&1 || fail 'brief-selected axes did not dispatch without a profile file'
  grep -Fx "good $dir/proj --mode local-only --yolo on --harness codex --model m2 --effort low" "$dir/spawn.log" >/dev/null || fail 'brief-selected axes did not reach automatic spawn'
  mv "$home/config/crew-dispatch.saved" "$home/config/crew-dispatch.json"
  # A briefed scout has no delivery contract: it launches as a scout, while an
  # installation audit still waits for the primary.
  for id in look audit; do
    FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" add "$id" "$id work" --repo demo --kind scout >/dev/null 2>&1 || fail "fixture: add $id"
    mkdir -p "$home/data/$id"
    printf '# Task\n## Captain'"'"'s intent\nx\n## Firstmate spec\ny\nDispatch category: standard\n' > "$home/data/$id/brief.md"
  done
  printf 'Installation audit: read-only\n' >> "$home/data/audit/brief.md"
  FM_HOME="$home" bash "$dir/bin/fm-autodispatch.sh" look >/dev/null 2>&1 || fail 'a briefed scout was not dispatched'
  grep -Fx "look $dir/proj --scout --harness claude --model m1 --effort medium" "$dir/spawn.log" >/dev/null ||
    fail "a scout did not launch as a scout: $(cat "$dir/spawn.log")"
  rc=0; FM_HOME="$home" bash "$dir/bin/fm-autodispatch.sh" audit >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 3 ] || fail "an installation audit scout must be left to the primary (exit $rc)"
  pass "autodispatch launches a briefed ship or scout with its category profile and leaves the rest to the primary"
}

test_missing_inputs_are_reported_together() {
  local dir=$TMP_ROOT/needs home id rc wait
  mkdir -p "$dir"; make_home "$dir" only-good; home="$dir/home"
  for id in bare no-contract-effort no-effort-only; do
    FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" add "$id" "$id work" --repo demo >/dev/null 2>&1 || fail "fixture: add $id"
    mkdir -p "$home/data/$id"
    printf '# Task\n## Captain'"'"'s intent\nx\n## Firstmate spec\ny\n' > "$home/data/$id/brief.md"
  done
  printf 'Dispatch category: without-effort\n' >> "$home/data/no-contract-effort/brief.md"
  printf 'Dispatch category: without-effort\nDelivery contract: mode=local-only\n' >> "$home/data/no-effort-only/brief.md"
  for id in bare no-contract-effort no-effort-only; do
    rc=0; FM_HOME="$home" bash "$dir/bin/fm-autodispatch.sh" "$id" >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 3 ] || fail "$id must be left to the primary (exit $rc)"
  done
  wait=$(cut -f 6- "$home/state/bare.dispatch-wait")
  assert_contains "$wait" "needs a 'Delivery contract: mode=' line, a 'Dispatch category:' line" \
    'a brief missing its contract and category named only one of them'
  wait=$(cut -f 6- "$home/state/no-contract-effort.dispatch-wait")
  assert_contains "$wait" "needs a 'Delivery contract: mode=' line, a 'Dispatch effort:' line" \
    'a brief missing its contract and effort named only one of them'
  assert_grep 'needs a recorded effort' "$home/state/no-effort-only.dispatch-wait" 'a single missing input lost its full instruction'
  [ ! -s "$dir/spawn.log" ] || fail 'a brief missing inputs reached the spawn'
  pass 'autodispatch names every missing brief input in one wait, and a lone one in full'
}

test_ordered_profiles_take_the_first_with_quota() {
  local dir=$TMP_ROOT/ordered home rc snap
  mkdir -p "$dir"; make_home "$dir" only-good; home="$dir/home"
  jq '.rules += [{"when":"critical","category":"ordered","reason_required":true,"use":[{"harness":"claude","model":"a1","effort":"high"},{"harness":"codex","model":"b1","effort":"xhigh"}]}]' \
    "$home/config/crew-dispatch.json" > "$home/config/crew-dispatch.next" && mv "$home/config/crew-dispatch.next" "$home/config/crew-dispatch.json"
  for id in ordered-unknown ordered-quota ordered-none no-why; do
    FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" add "$id" "$id work" --repo demo >/dev/null 2>&1 || fail "fixture: add $id"
    mkdir -p "$home/data/$id"
    printf '# Task\n## Captain'"'"'s intent\nx\n## Firstmate spec\ny\nDispatch category: ordered\nDelivery contract: mode=local-only\nShip branch: fm/%s\n' "$id" > "$home/data/$id/brief.md"
    [ "$id" = no-why ] || printf 'Dispatch rationale: cross-task review\n' >> "$home/data/$id/brief.md"
  done
  snap=$dir/snapshot.json
  printf '#!/bin/sh\n[ -s "%s" ] || exit 1\ncat "%s"\n' "$snap" "$snap" > "$dir/fakebin/quota-axi"
  chmod +x "$dir/fakebin/quota-axi"
  PATH="$dir/fakebin:$PATH" FM_HOME="$home" bash "$dir/bin/fm-autodispatch.sh" ordered-unknown >/dev/null 2>&1 ||
    fail 'an ordered category did not dispatch without a quota reading'
  grep -Fx "ordered-unknown $dir/proj --mode local-only --yolo on --harness claude --model a1 --effort high" "$dir/spawn.log" >/dev/null ||
    fail "unknown quota did not take the first profile: $(cat "$dir/spawn.log")"
  quota() {  # <claude percent> <claude runway> <codex percent> <codex runway>
    printf '{"schemaVersion":5,"providers":[{"provider":"claude","quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":%s,"runway":{"status":"%s"}}]}},{"provider":"codex","quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":%s,"runway":{"status":"%s"}}]}}]}\n' "$@" > "$snap"
  }
  quota 0 exhausted_now 40 through_reset
  PATH="$dir/fakebin:$PATH" FM_HOME="$home" bash "$dir/bin/fm-autodispatch.sh" ordered-quota >/dev/null 2>&1 ||
    fail 'an ordered category with quota left did not dispatch'
  grep -Fx "ordered-quota $dir/proj --mode local-only --yolo on --harness codex --model b1 --effort xhigh" "$dir/spawn.log" >/dev/null ||
    fail "an exhausted first profile was not skipped: $(cat "$dir/spawn.log")"
  quota 0 exhausted_now 0 exhausted_now
  rc=0; PATH="$dir/fakebin:$PATH" FM_HOME="$home" bash "$dir/bin/fm-autodispatch.sh" ordered-none >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 3 ] || fail "an ordered category with no quota left launched (exit $rc)"
  assert_grep 'out of quota' "$home/state/ordered-none.dispatch-wait" 'exhausted profiles did not wait on quota'
  [ "$(cut -f 1 "$home/state/ordered-none.dispatch-wait")" = capacity ] || fail 'a quota wait was not a capacity wait'
  rc=0; PATH="$dir/fakebin:$PATH" FM_HOME="$home" bash "$dir/bin/fm-autodispatch.sh" no-why >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 3 ] || fail "a category that requires a rationale launched without one (exit $rc)"
  assert_grep 'requires a rationale' "$home/state/no-why.dispatch-wait" 'the missing rationale was not named'
  [ "$(wc -l < "$dir/spawn.log")" -eq 2 ] || fail "an unlaunchable ordered task reached the spawn: $(cat "$dir/spawn.log")"
  pass 'autodispatch takes the first approved profile with quota from an ordered category, or the first when quota is unknown'
}

# Run the mixed queue through the native reader, watcher and dispatcher. The
# recorder replaces only the last boundary, where a harness would be started.
# shellcheck disable=SC2030,SC2031 # The watcher variables belong to this fixture subshell.
test_ready_dispatch_routes_by_type() (
  local dir=$TMP_ROOT/typed home state id kind rc
  mkdir -p "$dir"; make_home "$dir" only-good; home="$dir/home"; state="$home/state"
  export FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$home/config" FM_DIAGNOSTICS=0
  export FM_ROOT_OVERRIDE="$dir"
  for id in scout-old scout-new audit explicit-host reserved-host replay-scout gone no-repo; do
    case "$id" in *-host) kind=host ;; gone|no-repo) kind=ship ;; *) kind=scout ;; esac
    local row=(add "$id" "$id" --kind "$kind")
    case "$id" in *-host|no-repo) ;; *) row+=(--repo demo) ;; esac
    bash "$ROOT/bin/fm-tasks-axi.sh" "${row[@]}" >/dev/null || fail "add $id"
    mkdir -p "$home/data/$id"
    printf '# Task\n## Captain'"'"'s intent\nx\n## Firstmate spec\ny\nDispatch category: standard\n' > "$home/data/$id/brief.md"
  done
  printf 'Installation audit: read-only\n' >> "$home/data/audit/brief.md"
  cp "$home/data/good/brief.md" "$home/data/no-repo/brief.md"
  bash "$ROOT/bin/fm-tasks-axi.sh" hold gone --kind external --reason fixture >/dev/null || fail 'hold gone'
  # The dispatch order was explicitly selected before capacity deferred it.
  { printf '%s\n' "$dir/proj"; printf '%s\0' replay-scout "$dir/proj" --scout --harness codex --model chosen --effort high; } > "$state/replay-scout.spawn-deferred"
  cat > "$dir/bin/fm-spawn.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_ROOT_OVERRIDE/spawn.log"
if [ "$1" = scout-old ] && [ ! -f "$FM_HOME/recovered" ]; then
  echo 'error: fixture transient launch failure' >&2
  exit 1
fi
printf 'kind=fixture\n' > "$FM_STATE_OVERRIDE/$1.meta"
SH
  chmod +x "$dir/bin/fm-spawn.sh"

  . "$dir/bin/fm-watch.sh"
  wake() { :; }
  # Carry an action emitted by the ship-only selector from the old installation.
  fm_dispatch_wait_record scout-old dependency intake-delivery 'brief has no ship delivery contract' || fail 'seed old wait'
  fm_dispatch_wait_read scout-old || fail 'read old wait'
  local old_key
  old_key=$(fm_dispatch_wait_key)
  fm_dispatch_wait_publish scout-old >/dev/null || fail 'seed old action'
  fm_dispatch_wait_record reserved-host permission backlog-hold 'fixture admission refusal' || fail 'seed native refusal'
  cp "$state/reserved-host.dispatch-wait" "$dir/native-wait.before"

  rc=0; bash "$dir/bin/fm-autodispatch.sh" gone >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 78 ] && [ ! -f "$state/gone.dispatch-wait" ] || fail 'ineligible direct launch created an intake wait'
  rc=0; bash "$dir/bin/fm-autodispatch.sh" replay-scout >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 75 ] && [ ! -f "$state/replay-scout.dispatch-wait" ] || fail 'fresh launcher took ownership of the saved scout order'

  tick() {
    ready_work_tick rearm || fail 'ready-work tick failed'
    if [ -s "$state/.spawn-retry.pid" ]; then
      local pid
      IFS= read -r pid < "$state/.spawn-retry.pid"
      wait "$pid" || fail 'ready-work launch did not finish'
    fi
  }
  tick; tick; tick
  grep -Fxq "replay-scout $dir/proj --scout --harness codex --model chosen --effort high" "$dir/spawn.log" || fail 'saved scout order changed'
  grep -Fxq "good $dir/proj --mode local-only --yolo on --harness claude --model m1 --effort medium" "$dir/spawn.log" || fail 'legacy ship did not launch'
  grep -Fxq "scout-new $dir/proj --scout --harness claude --model m1 --effort medium" "$dir/spawn.log" || fail 'new scout did not launch'
  ! grep -Eq '^(explicit-host|reserved-host|audit|gone|no-repo) ' "$dir/spawn.log" || fail 'an ineligible fresh task reached launch'
  cmp -s "$dir/native-wait.before" "$state/reserved-host.dispatch-wait" || fail 'selection changed the owner or retry condition of a refusal'
  assert_grep 'bin/fm-spawn.sh explicit-host --host' "$state/.wake-queue" 'host must have its explicit launch action'
  assert_grep 'bin/fm-spawn.sh audit --scout --installation' "$state/.wake-queue" 'installation scout must have its explicit launch action'
  [ "$(grep -c 'primary-action:explicit-host:' "$state/.wake-queue")" -eq 1 ] || fail 'explicit host action repeated'
  assert_grep 'task has no repo' "$state/no-repo.dispatch-wait" 'missing repo must be diagnosed separately'
  assert_grep 'fixture transient launch failure' "$state/scout-old.dispatch-wait" 'old scout action masked its new failure'
  [ ! -f "$state/primary-actions/scout-old/$old_key" ] || fail 'old ship action still open'
  [ "$(grep -c '^scout-old ' "$dir/spawn.log")" -eq 1 ] || fail 'scout retried before its wait elapsed'

  # Force the retry deadline to expire without changing the configured interval.
  touch -t 200001010000 "$state/scout-old.dispatch-wait"
  tick; tick
  [ "$(grep -c '^scout-old ' "$dir/spawn.log")" -eq 2 ] || fail 'second failure did not restart the retry clock'
  [ "$(grep -c 'primary-action:scout-old:dispatch-internal' "$state/.wake-queue")" -eq 1 ] || fail 'second failure emitted a duplicate action'
  bash "$ROOT/bin/fm-tasks-axi.sh" hold explicit-host --kind external --reason fixture >/dev/null || fail 'hold host'
  : > "$home/recovered"
  FM_DISPATCH_INTERNAL_RETRY_SECONDS=0 tick
  [ "$(grep -c '^scout-old ' "$dir/spawn.log")" -eq 3 ] || fail 'old scout did not retry after recovery'
  [ ! -f "$state/scout-old.dispatch-wait" ] || fail 'successful retry kept its wait'
  [ ! -f "$state/explicit-host.dispatch-wait" ] || fail 'explicit action survived loss of eligibility'
  [ "$(grep -c '^replay-scout ' "$dir/spawn.log")" -eq 1 ] || fail 'saved order was replayed twice'
  pass 'mixed queue preserves fresh ship/scout, explicit routes, saved arguments, and the native retry condition'
)

# The primary's own procedure: scaffold the brief, fill it, leave it queued.
# The scaffold must record what the category leaves open, and the watcher's
# dispatcher must wait until the task sections are written.
test_scaffolded_ship_launches_itself() {
  local dir=$TMP_ROOT/scaffold home id=scaffolded out rc
  mkdir -p "$dir"; make_home "$dir" only-good; home="$dir/home"
  jq '.rules += [{"when":"hard","category":"open-effort","use":{"harness":"claude","model":"m4"}}]' \
    "$home/config/crew-dispatch.json" > "$home/config/crew-dispatch.next" && mv "$home/config/crew-dispatch.next" "$home/config/crew-dispatch.json"
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" add "$id" "$id work" --repo demo >/dev/null 2>&1 || fail "fixture: add $id"
  rc=0; out=$(FM_HOME="$home" bash "$ROOT/bin/fm-brief.sh" "$id" demo --mode local-only --category open-effort 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "a ship brief left the category's open effort unrecorded"
  assert_contains "$out" '--dispatch-effort' "the scaffold refusal must name the missing option"
  [ ! -e "$home/data/$id/brief.md" ] || fail "a refused scaffold left a brief behind"
  FM_HOME="$home" bash "$ROOT/bin/fm-brief.sh" "$id" demo --mode local-only --category open-effort --dispatch-effort high >/dev/null 2>&1 ||
    fail "cannot scaffold the ship brief with its selected effort"
  rc=0; out=$(FM_HOME="$home" bash "$dir/bin/fm-autodispatch.sh" "$id" 2>&1) || rc=$?
  [ "$rc" -eq 3 ] || fail "an unfilled scaffold must not launch (exit $rc)"
  assert_contains "$out" 'brief is not written yet' "an unfilled scaffold needs its own reason: $out"
  [ ! -s "$dir/spawn.log" ] || fail "an unfilled scaffold reached the spawn"
  python3 - "$home/data/$id/brief.md" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1])
p.write_text(p.read_text().replace('{TASK}', 'Fix the queue.').replace('{FIRSTMATE_SPEC}', 'Find the cause.').replace('{CAPTAIN_REQUIREMENTS}', '1. Fix the queue.'))
PY
  FM_HOME="$home" bash "$dir/bin/fm-autodispatch.sh" "$id" >/dev/null 2>&1 || fail "the written brief was not launched automatically"
  grep -Fx "$id $dir/proj --mode local-only --yolo on --harness claude --model m4 --effort high" "$dir/spawn.log" >/dev/null ||
    fail "wrong automatic spawn: $(cat "$dir/spawn.log")"
  : > "$home/data/good/brief.md"
  rc=0; out=$(FM_HOME="$home" bash "$dir/bin/fm-autodispatch.sh" good 2>&1) || rc=$?
  [ "$rc" -eq 3 ] || fail "an empty brief must not launch (exit $rc)"
  assert_contains "$out" 'brief is not written yet' "an empty brief must not be reported as a delivery problem: $out"
  pass "a scaffolded ship records its open dispatch axes and launches itself once its brief is written"
}

# The projection predates native admission: publish a record and acquire a
# spawn lock during the capacity query, after the queued snapshot was read.
test_snapshot_races_native_dispatch() (
  local dir=$TMP_ROOT/snapshot-race home state
  mkdir -p "$dir"; make_home "$dir" only-good; home="$dir/home"; state="$home/state"
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" hold good --kind external --reason fixture >/dev/null || fail 'fixture: hold good'
  for id in published active missing; do
    FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" add "$id" "$id" --repo demo >/dev/null || fail 'fixture: add row'
  done
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$home/config" FM_UNBRIEFED_GRACE_SECS=0 bash -c '
    . "$1/bin/fm-watch.sh"
    watcher_capacity_query() {
      mkdir -p "$STATE/.spawn-active.lock"
      printf "%s\n" "$$" > "$STATE/.spawn-active.lock/pid"
      printf "kind=ship\n" > "$STATE/published.meta"
      FM_CHECK_RESULT="{\"verdict\":{\"admit\":true,\"free_lanes\":2}}"
    }
    wake() { :; }
    ready_work_tick
  ' _ "$ROOT" || fail 'race tick failed'
  grep -F 'missing: no brief yet' "$state/.wake-queue" >/dev/null || fail 'genuinely unbriefed work disappeared'
  ! grep -E 'published: no brief|active: no brief' "$state/.wake-queue" >/dev/null || fail 'native dispatch was reported as unbriefed'
  rm -f -- "$state/published.meta" "$state/.spawn-active.lock/pid" "$state/.ready-work-wake"
  rmdir "$state/.spawn-active.lock"
  : > "$state/.wake-queue"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$home/config" FM_UNBRIEFED_GRACE_SECS=0 bash -c '
    . "$1/bin/fm-watch.sh"
    watcher_capacity_query() { FM_CHECK_RESULT="{\"verdict\":{\"admit\":true,\"free_lanes\":2}}"; }
    wake() { :; }
    ready_work_tick
  ' _ "$ROOT" || fail 'retry tick failed'
  grep -F 'published: no brief yet' "$state/.wake-queue" >/dev/null || fail 'failed dispatch did not become eligible again'
  grep -F 'active: no brief yet' "$state/.wake-queue" >/dev/null || fail 'released dispatch did not become eligible again'
  # A task can publish its native record after selection but before the
  # background launcher reports its refusal. An older wait must not wake it.
  cat > "$dir/bin/fm-autodispatch.sh" <<'SH'
#!/usr/bin/env bash
printf 'attempted\n' > "$FM_HOME/attempted"
printf 'kind=ship\n' > "$FM_STATE_OVERRIDE/good.meta"
exit 3
SH
  chmod +x "$dir/bin/fm-autodispatch.sh"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$home/config" bash -c '
    . "$1/bin/fm-watch.sh"
    SCRIPT_DIR="$2/bin"
    fm_dispatch_wait_read() { return 0; }
    fm_dispatch_wait_publish() { printf "unexpected\n" > "$FM_HOME/published-wait"; }
    ready_launch_start "" good
    IFS= read -r pid < "$STATE/.spawn-retry.pid"
    wait "$pid"
  ' _ "$ROOT" "$dir" || fail 'background launch did not complete'
  [ -f "$home/attempted" ] && [ -f "$state/good.meta" ] || fail 'background transition was not exercised'
  [ ! -e "$home/published-wait" ] || fail 'background refusal published a wait for dispatched work'
  pass 'native publication and live spawn are excluded after the snapshot, and released work returns'
)

test_watcher_launches_ready_work() {
  local dir=$TMP_ROOT/watch home state out child i rev
  mkdir -p "$dir"; make_home "$dir"; home="$dir/home"; state="$home/state"; out="$dir/watch.out"
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" update good --priority 4 >/dev/null || fail "fixture: start good with low priority"
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" update fail-one --priority 1 >/dev/null || fail "fixture: start fail-one ahead"
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" work continuations |
    jq -e '.tasks[0].id == "fail-one"' >/dev/null || fail "fixture: identify the original first dispatch"
  rev=$(FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" work plan.status | jq -er '.rev') ||
    fail 'fixture: read native work revision'
  jq -nc --arg rev "$rev" '{op:"set_priority", target:"task:good", value:0, actor:"captain",
      request_id:"captain-priority-fixture", expected_rev:$rev}' |
    FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" work apply |
    jq -e '.state == "applied"' >/dev/null || fail 'capture the captain priority in Mi orden'
  rev=$(FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" work plan.status | jq -er '.rev') || fail 'read work revision'
  jq -nc --arg rev "$rev" '{op:"move", target:"request:fail-one", before:"request:good",
      actor:"captain", request_id:"captain-previous-order-fixture", expected_rev:$rev}' |
    FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" work apply |
    jq -e '.state == "applied"' >/dev/null || fail 'save the earlier manual placement'
  rev=$(FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" work plan.status | jq -er '.rev') || fail 'read work revision'
  jq -nc --arg rev "$rev" '{op:"set_priority", target:"project:demo", value:3,
      actor:"captain", request_id:"captain-inherited-order-fixture", expected_rev:$rev}' |
    FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" work apply |
    jq -e '.state == "applied"' >/dev/null || fail 'fixture: apply the inherited project priority'
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" work continuations |
    jq -e '.tasks[0].id == "fail-one"' >/dev/null || fail "fixture: the previous placement must conflict with the new order"
  rev=$(FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" work plan.status | jq -er '.rev') || fail 'read work revision'
  jq -nc --arg rev "$rev" '{op:"dispatch_first", target:"task:good", reason:"Dispatch this task first",
      actor:"captain", request_id:"captain-next-dispatch-fixture", expected_rev:$rev}' |
    FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" work apply |
    jq -e '.state == "applied"' >/dev/null || fail 'register the later explicit order'
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" add verify-work 'Verify phase completion' --repo demo --kind scout >/dev/null ||
    fail "fixture: the accepted verification must enter the canonical queue"
  fm_test_track_watcher_state "$state"
  date +%s > "$state/.cleanup-low-disk"; date +%s > "$state/.last-info-summary"
  printf '%s\n' 'error: another Treehouse slot allocation or return is in progress for fixture; refusing to race it' > "$state/.autodispatch-failed-good"
  # An older background retry kept only the cleanup line after a launch error.
  printf '%s\n' 'warning: herdr presentation cleanup could not verify the exact pane; refusing focus-unsafe pane close' > "$state/.autodispatch-failed-fail-one"
  PATH="$dir/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=600 FM_DIAGNOSTICS=0 FM_UNBRIEFED_GRACE_SECS=0 \
    bash "$dir/bin/fm-watch.sh" > "$out" 2>&1 &
  # shellcheck disable=SC2031 # $! belongs to the watcher launched above in this shell.
  child=$!
  for ((i=0; i<900; i++)); do
    grep -qF 'review and dispatch' "$state/.wake-queue" 2>/dev/null && break
    kill -0 "$child" 2>/dev/null || break
    sleep 0.1
  done
  kill -TERM "$child" 2>/dev/null; for ((i=0; i<50; i++)); do kill -0 "$child" 2>/dev/null || break; sleep 0.1; done; kill -KILL "$child" 2>/dev/null; wait "$child" 2>/dev/null || true
  # The launches run outside the poll, and a later poll reports them.
  wait_ready_launch "$state"
  # The primary drains the first wake before it rearms the watcher.
  mv -- "$state/.wake-queue" "$dir/first-wakes" || fail 'fixture: drain the first wake'
  run_watch_until "$dir" "$state" 'launched automatically' "$state/.wake-queue" 60 FM_UNBRIEFED_GRACE_SECS=0 ||
    fail "a later poll did not report the launch: $(cat "$state/.wake-queue" "$dir/watch-run.out" 2>&1)"
  cat "$dir/first-wakes" "$state/.wake-queue" > "$dir/wakes"
  grep -q "^good " "$dir/spawn.log" || fail "watcher did not launch the ready task: $(cat "$out")"
  grep -q '^fail-one ' "$dir/spawn.log" || fail "watcher did not try the second ready task"
  [ "$(head -n 1 "$dir/spawn.log" | cut -d ' ' -f1)" = good ] || fail "a lower priority task launched first"
  grep -q '^held ' "$dir/spawn.log" && fail "held task was launched"
  [ "$(grep -c '^fail-one ' "$dir/spawn.log")" -eq 1 ] || fail "failed launch was retried"
  grep -F 'launched automatically' "$dir/wakes" | grep -F good >/dev/null || fail "no launch wake: $(cat "$dir/wakes" 2>&1; echo OUT; cat "$out"; ls -a "$state")"
  grep -F 'primary-action:fail-one:dispatch-internal' "$dir/wakes" | grep -F 'error: boom' >/dev/null ||
    fail "no failure wake: $(cat "$dir/wakes")"
  # An unlaunchable briefed task reaches the primary as its own dispatch wait.
  grep -F 'primary-action:plain:dispatch-dependency' "$dir/wakes" |
    grep -Fq 'brief has no ship delivery contract' ||
    fail "a free lane wake must send the dispatch diagnosis to the primary"
  assert_grep 'verify-work: no brief yet, so autodispatch skips it' "$dir/wakes" "a queued row with no brief must reach the primary watcher"
  pass "watcher launches ready work itself, reports a failed launch once, and still wakes the primary for the rest"
}

# Ready launches run outside the poll; wait for the one in flight to finish.
settle_ready_launch() {  # <state>; 1 while a launch is still in flight after 90 s
  local pid i
  [ -s "$1/.spawn-retry.pid" ] || return 0
  pid=$(cat "$1/.spawn-retry.pid")
  for ((i=0; i<900; i++)); do is_live_non_zombie "$pid" || return 0; sleep 0.1; done
  return 1
}
wait_ready_launch() {  # <state>
  settle_ready_launch "$1" || fail 'the ready launch did not finish'
}

# Run a real watcher until <pattern> shows in <file> or <seconds> pass; extra arguments are environment.
run_watch_until() {
  local dir=$1 state=$2 pattern=$3 file=$4 seconds=$5 child i; shift 5
  env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_STATE_OVERRIDE="$state" \
    FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=600 FM_DIAGNOSTICS=0 "$@" \
    bash "$dir/bin/fm-watch.sh" > "$dir/watch-run.out" 2>&1 &
  # shellcheck disable=SC2031 # $! belongs to the watcher launched above in this shell.
  child=$!
  for ((i=0; i<seconds*10; i++)); do
    grep -qF -- "$pattern" "$file" 2>/dev/null && break
    kill -0 "$child" 2>/dev/null || break
    sleep 0.1
  done
  kill -TERM "$child" 2>/dev/null || true
  wait_for_exit "$child" 100 || true
  kill -KILL "$child" 2>/dev/null || true
  wait "$child" 2>/dev/null || true
  grep -qF -- "$pattern" "$file" 2>/dev/null && return 0
  # A launch the watcher started runs on outside its poll and can outlast it.
  settle_ready_launch "$state" || return 1
  grep -qF -- "$pattern" "$file" 2>/dev/null
}

test_watcher_reselects_when_the_first_task_resumes() {
  local dir=$TMP_ROOT/reselect home state rev op
  make_home "$dir" only-good
  home="$dir/home"; state="$home/state"
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" add fallback 'Second choice' --repo demo >/dev/null ||
    fail 'fixture: add the next eligible task'
  mkdir -p "$home/data/fallback"
  sed 's|fm/good|fm/fallback|' "$home/data/good/brief.md" > "$home/data/fallback/brief.md"
  for op in dispatch_first set_pause; do
    rev=$(FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" work plan.status | jq -er '.rev') || fail 'read work revision'
    jq -nc --arg op "$op" --arg rev "$rev" '{op:$op, target:"task:good", expected_rev:$rev,
         reason:"Captain reserves the first dispatch", request_id:("captain-watch-"+$op)}' |
      FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" work apply |
      jq -e '.state == "applied"' >/dev/null || fail "fixture: apply $op"
  done
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" work continuations |
    jq -e '[.tasks[].id] == ["fallback"]' >/dev/null || fail 'fixture: first task should be ineligible'
  cat > "$dir/bin/fm-spawn.sh" <<SH
#!/usr/bin/env bash
set -euo pipefail
tasks() { bash "$dir/bin/fm-tasks-axi.sh" "\$@"; }
if [ "\$1" = fallback ] && [ ! -e "$dir/first-resumed" ]; then
  rev=\$(tasks work plan.status | jq -er '.rev')
  jq -nc --arg rev "\$rev" '{op:"clear_pause", target:"task:good", expected_rev:\$rev,
      request_id:"captain-watch-resume"}' |
    env -u FM_AUTODISPATCH bash "$dir/bin/fm-tasks-axi.sh" work apply |
    jq -e '.state == "applied"' >/dev/null
  printf '%s\n' resumed > "$dir/first-resumed"
fi
if ! gate=\$(tasks work dispatch-check --task "\$1" --order-revision "\$FM_WORK_DISPATCH_ORDER"); then
  jq -e '.code == "dispatch_order_changed"' <<< "\$gate" >/dev/null || exit 1
  exit 78
fi
tasks start "\$1" >/dev/null
printf '%s\n' "\$1" >> "$dir/spawn.log"
SH
  fm_test_track_watcher_state "$state"
  date +%s > "$state/.cleanup-low-disk"; date +%s > "$state/.last-info-summary"
  run_watch_until "$dir" "$state" resumed "$dir/first-resumed" 120 ||
    fail "the pause was not lifted during automatic dispatch: $(cat "$dir/watch-run.out" "$state/.wake-queue" 2>/dev/null)"
  wait_ready_launch "$state"
  # The watcher returns to its primary for the resume notification before rearming.
  [ ! -f "$state/.wake-queue" ] || mv -- "$state/.wake-queue" "$dir/first-wakes"
  run_watch_until "$dir" "$state" good "$dir/spawn.log" 120 ||
    fail "the watcher did not launch the newly eligible task: $(cat "$dir/watch-run.out" "$state/.wake-queue" 2>/dev/null)"
  wait_ready_launch "$state"
  [ "$(head -n 1 "$dir/spawn.log")" = good ] || fail 'the superseded selection launched ahead of the resumed task'
  pass 'the watcher reselects before delivery when the first task becomes eligible'
}

# Work queued after the general pause began may serve the current course: it
# stays paused, but the primary hears of it once. Rows that predate the pause
# stay quiet, and a row the primary admits leaves the paused path.
test_work_queued_during_the_pause_reaches_the_primary_once() {
  local dir=$TMP_ROOT/pause-arrival home state
  mkdir -p "$dir"; make_home "$dir" only-good; home="$dir/home"; state="$home/state"
  fm_test_track_watcher_state "$state"
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" add before 'queued before the pause' --repo demo >/dev/null 2>&1 ||
    fail "fixture: add before"
  touch -t 202001010000 "$home/data/before/creation.json"
  [ ! -f "$home/data/good/creation.json" ] || touch -t 202001010000 "$home/data/good/creation.json"
  printf '%s\nFixture pause\n' "$(($(date +%s) - 1))" > "$state/.pause-general"
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" add arrived 'queued during the pause' --repo demo >/dev/null 2>&1 ||
    fail "fixture: add arrived"
  : > "$dir/spawn.log"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$home/config" bash -c '
    . "$1/bin/fm-watch.sh"
    wake() { :; }
    ready_work_tick || exit 1
    ready_work_tick
  ' _ "$ROOT" || fail 'the ready-work ticks failed'
  [ "$(grep -c 'pause-arrival-arrived' "$state/.wake-queue" 2>/dev/null)" = 1 ] ||
    fail "work queued during the pause did not reach the primary exactly once: $(cat "$state/.wake-queue" 2>&1)"
  grep -F 'pause-arrival-arrived' "$state/.wake-queue" | grep -F 'bin/fm-pause-general.sh' >/dev/null ||
    fail "the notice names no admission path: $(cat "$state/.wake-queue")"
  ! grep -qE 'pause-arrival-(before|good)' "$state/.wake-queue" ||
    fail "work that predates the pause was reported: $(cat "$state/.wake-queue")"
  [ ! -s "$dir/spawn.log" ] || fail "a paused row reached the spawn: $(cat "$dir/spawn.log")"
  [ ! -e "$state/owned-waits/dispatch/good" ] ||
    fail 'a task deliberately excluded by the general pause accrued dispatch debt'
  pass 'work queued during the general pause reaches the primary once and stays paused'
}

# An unbriefed queued ship is never launched, so its absence must reach the
# primary once, after the add-then-brief grace, and the written brief launches.
test_unbriefed_queued_ship_reaches_the_primary() {
  local dir=$TMP_ROOT/unbriefed home state seen
  mkdir -p "$dir"; make_home "$dir" only-good; home="$dir/home"; state="$home/state"
  fm_test_track_watcher_state "$state"
  date +%s > "$state/.cleanup-low-disk"; date +%s > "$state/.last-info-summary"
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" add nobrief 'queued with no brief' --repo demo >/dev/null 2>&1 || fail "fixture: add nobrief"
  : > "$dir/spawn.log"; mv "$home/data/good" "$dir/good-brief"
  run_watch_until "$dir" "$state" '' "$state/.unbriefed-seen-nobrief" 30 FM_UNBRIEFED_GRACE_SECS=3600 ||
    fail "the first sighting of the unbriefed row was not recorded: $(cat "$dir/watch-run.out")"
  ! grep -qF 'nobrief' "$state/.wake-queue" 2>/dev/null || fail "the notice arrived inside the grace period: $(cat "$state/.wake-queue")"
  # A pass without a free lane, or one that skips the row, keeps the grace clock.
  seen=$(cat "$state/.unbriefed-seen-nobrief")
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$home/config" FM_UNBRIEFED_GRACE_SECS=0 bash -c '
    . "$1/bin/fm-watch.sh"
    watcher_capacity_query() { FM_CHECK_RESULT="{\"verdict\":{\"admit\":false,\"free_lanes\":0,\"reasons\":[\"fixture\"]}}"; }
    wake() { :; }
    ready_work_tick || exit 1
    fm_general_pause_applies() { [ "$2" = nobrief ]; }
    ready_work_tick
  ' _ "$ROOT" || fail 'the ticks without a free lane failed'
  [ "$(cat "$state/.unbriefed-seen-nobrief" 2>/dev/null)" = "$seen" ] ||
    fail "a pass without a free lane, or one that skipped the row, restarted the brief grace"
  ! grep -qF 'nobrief' "$state/.wake-queue" 2>/dev/null || fail "the notice arrived without a free lane: $(cat "$state/.wake-queue")"
  run_watch_until "$dir" "$state" 'nobrief: no brief yet' "$state/.wake-queue" 20 FM_UNBRIEFED_GRACE_SECS=0 ||
    fail "an unbriefed queued ship never reached the primary: $(cat "$state/.wake-queue" "$dir/watch-run.out" 2>&1)"
  grep -F 'ready-work:primary:dispatch' "$state/.wake-queue" | grep -F 'bin/fm-brief.sh' >/dev/null || fail "the notice names no action"
  [ "$(grep -c 'ready-work:primary:dispatch' "$state/.wake-queue")" -eq 1 ] || fail "the notice was queued more than once"
  [ ! -s "$dir/spawn.log" ] || fail "a row with no brief reached the spawn"
  : > "$state/.wake-queue"  # the primary drained the notice
  mkdir -p "$home/data/nobrief"; cp "$dir/good-brief/brief.md" "$home/data/nobrief/brief.md"
  sed -i.bak 's/good/nobrief/' "$home/data/nobrief/brief.md"; rm -f "$home/data/nobrief/brief.md.bak"
  # The launch runs outside the poll. When another wake ends that turn first,
  # the primary drains it and the next watcher reports the launch.
  run_watch_until "$dir" "$state" 'launched automatically with its dispatch rules: nobrief' "$state/.wake-queue" 30 FM_UNBRIEFED_GRACE_SECS=0 ||
    { wait_ready_launch "$state"; : > "$state/.wake-queue"
      run_watch_until "$dir" "$state" 'launched automatically with its dispatch rules: nobrief' "$state/.wake-queue" 30 FM_UNBRIEFED_GRACE_SECS=0; } ||
    fail "the watcher did not report the launch of the briefed row: $(cat "$dir/watch-run.out")"
  grep -q '^nobrief ' "$dir/spawn.log" || fail "the briefed row did not reach the spawn"
  [ ! -f "$state/.unbriefed-seen-nobrief" ] || fail "the grace marker outlived the missing brief"
  pass "a queued ship with no brief reaches the primary once with its action, and launches once briefed"
}

# Ready work that stays unlaunched while lanes are free pages the primary as a
# Firstmate fault, with its cause, once per cause, and clears when held.
test_ready_work_stall_pages_a_firstmate_fault() {
  local dir=$TMP_ROOT/ready-stall home state queue first notify i
  mkdir -p "$dir"; make_home "$dir" only-good; home="$dir/home"; state="$home/state"; queue="$state/.wake-queue"
  # The captain hears of the fault directly, once per cause.
  cat > "$dir/notify.sh" <<SH
#!/usr/bin/env bash
printf '%s|%s\\n' "\$1" "\$2" >> "$dir/captain.log"
SH
  printf '["bash", "%s"]\n' "$dir/notify.sh" > "$dir/notify.json"
  notify=FM_NOTIFICATION_COMMAND_FILE=$dir/notify.json
  # An unrelated fault is not a duplicate of the stalled-task notification.
  printf '%s\n' 'captain-fault|unrelated ready-work view failure' > "$dir/captain.log"
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" hold good --kind external --reason fixture >/dev/null || fail "fixture: hold good"
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" add fail-stall 'Launch that keeps failing' --repo demo --kind ship >/dev/null || fail "fixture: add fail-stall"
  mkdir -p "$home/data/fail-stall"
  printf '# Task\n## Captain'"'"'s intent\nx\n## Firstmate spec\ny\nDispatch category: standard\nDelivery contract: mode=local-only\nShip branch: fm/fail-stall\n' > "$home/data/fail-stall/brief.md"
  fm_test_track_watcher_state "$state"
  date +%s > "$state/.cleanup-low-disk"; date +%s > "$state/.last-info-summary"
  # An installed home may already have a verdict from a failed launch.
  printf '%s\n' 'error: boom' > "$state/.autodispatch-failed-fail-stall"
  # Another wake can end a watcher pass first; the next watcher pages it.
  for i in 1 2 3; do
    run_watch_until "$dir" "$state" 'fail-stall (' "$queue" 120 FM_READY_STALL_SECS=0 FM_OBLIGATION_SECONDS=3600 "$notify" || :
    grep -F 'FIRSTMATE FAULT' "$queue" | grep -qF 'fail-stall (' && break
    wait_ready_launch "$state"
    # The primary drains the individual failure notice before it rearms.
    : > "$queue"
  done
  grep -qF 'FIRSTMATE FAULT' "$queue" ||
    fail "a stalled ready task did not page a Firstmate fault: $(cat "$queue" "$dir/watch-run.out" 2>&1)"
  grep -F 'FIRSTMATE FAULT' "$queue" | grep -F 'fail-stall (' | grep -Fq 'error: boom' ||
    fail "the fault does not name the task and its cause: $(grep -F 'FIRSTMATE FAULT' "$queue")"
  i=0
  while [ "$i" -lt 100 ] && ! grep -Fq 'captain-fault|Firstmate cannot start work: ready work has not launched: fail-stall (' "$dir/captain.log"; do sleep 0.1; i=$((i + 1)); done
  grep -F 'captain-fault|Firstmate cannot start work: ready work has not launched' "$dir/captain.log" | grep -Fq 'fail-stall (' ||
    fail "the captain was not told that work cannot start: $(cat "$dir/captain.log" 2>&1)"
  # An unacknowledged wake is delivered again by the next watcher; a new page would be another row.
  first=$(grep -F 'FIRSTMATE FAULT' "$queue" | grep -F 'fail-stall (')
  : > "$queue"
  run_watch_until "$dir" "$state" 'never-appears' "$queue" 20 FM_READY_STALL_SECS=0 FM_OBLIGATION_SECONDS=3600 "$notify" || true
  # One redelivery of the original row is allowed; any additional row for
  # this cause is a duplicate. Other faults do not describe this stall.
  duplicate_stall_notice() {  # <queue> <original row>
    local rows count
    rows=$(grep -F 'FIRSTMATE FAULT' "$1" | grep -F 'fail-stall (' || :)
    [ -n "$rows" ] || return 1
    count=$(printf '%s\n' "$rows" | wc -l | tr -d ' ')
    [ "$count" -gt 1 ] || [ "$rows" != "$2" ]
  }
  printf '%s\n' 'FIRSTMATE FAULT: unrelated cause' "$first" > "$dir/queue-probe"
  ! duplicate_stall_notice "$dir/queue-probe" "$first" || fail 'fixture: unrelated fault counted as a stall duplicate'
  printf '%s\n' "$first" >> "$dir/queue-probe"
  duplicate_stall_notice "$dir/queue-probe" "$first" || fail 'fixture: a second stall row went undetected'
  ! duplicate_stall_notice "$queue" "$first" ||
    fail "an unchanged stall paged again: $(cat "$queue")"
  [ "$(grep -cF 'captain-fault|Firstmate cannot start work: ready work has not launched: fail-stall (' "$dir/captain.log")" -eq 1 ] || fail "an unchanged stall notified the captain again: $(cat "$dir/captain.log")"
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" hold fail-stall --kind external --reason fixture >/dev/null || fail "fixture: hold fail-stall"
  for _ in 1 2 3; do
    : > "$queue"
    run_watch_until "$dir" "$state" 'never-appears' "$queue" 30 FM_READY_STALL_SECS=0 FM_OBLIGATION_SECONDS=3600 || true
    [ -e "$state/owned-waits/dispatch/fail-stall" ] || break
  done
  [ ! -e "$state/owned-waits/dispatch/fail-stall" ] ||
    fail "a held task kept its stall record: $(printf "%s " "$state"/.ready-stall-*)"
  pass "ready work unlaunched with free lanes pages one Firstmate fault, tells the captain once, and clears once held"
}

# A real capacity decision must start the unattended clock even with zero lanes.
test_capacity_denial_pages_a_firstmate_fault() {
  local dir=$TMP_ROOT/capacity-denial home state queue report i
  make_home "$dir" only-good
  home="$dir/home"; state="$home/state"; queue="$state/.wake-queue"
  printf '1\nFixture pause\ngood\n' > "$state/.pause-general"
  # The occupied lane needs no live harness for capacity to count it.
  printf '1\nmax-load1 1000\n' > "$home/config/lane-capacity"
  printf 'kind=ship\n' > "$state/occupied.meta"
  date +%s > "$state/.cleanup-low-disk"; date +%s > "$state/.last-info-summary"
  fm_test_track_watcher_state "$state"
  for i in 1 2 3; do
    run_watch_until "$dir" "$state" 'FIRSTMATE FAULT' "$queue" 40 \
      FM_USAGE_PROFILE=off FM_OWNED_WAIT_SECS=1 FM_OBLIGATION_SECONDS=3600 || :
    grep -Fq 'FIRSTMATE FAULT' "$queue" 2>/dev/null && break
  done
  grep -F 'FIRSTMATE FAULT' "$queue" | grep -F 'good (' | grep -Fq 'full: 1 of 1 lanes' ||
    fail "capacity denial did not page the primary with its cause: $(cat "$dir/watch-run.out" "$queue")"
  [ ! -e "$dir/spawn.log" ] || fail 'capacity denial still launched work'
  report=$(FM_HOME="$home" FM_USAGE_PROFILE=off FM_OWNED_WAIT_SECS=1 python3 -B "$ROOT/bin/fm-budgets.py" autonomy) ||
    fail 'read the current waits'
  jq -e '.invariants.eligible_work_unattended.waits[] | select(.id == "good" and .paged and .age_s >= 1)' \
    <<< "$report" >/dev/null || fail 'readback omitted the paged wait'
  : > "$queue"
  run_watch_until "$dir" "$state" 'FIRSTMATE FAULT' "$queue" 5 \
    FM_USAGE_PROFILE=off FM_OWNED_WAIT_SECS=1 FM_OBLIGATION_SECONDS=3600 && fail 'the same denial paged again'
  printf 'kind=ship\n' > "$state/occupied-too.meta"
  run_watch_until "$dir" "$state" 'FIRSTMATE FAULT' "$queue" 5 \
    FM_USAGE_PROFILE=off FM_OWNED_WAIT_SECS=1 FM_OBLIGATION_SECONDS=3600 && fail 'a changed lane count paged for the same constraint'
  printf '1\nmax-load1 1000\nmin-disk-gb 1000000\n' > "$home/config/lane-capacity"
  run_watch_until "$dir" "$state" 'under 1000000 GB' "$queue" 40 \
    FM_USAGE_PROFILE=off FM_OWNED_WAIT_SECS=1 FM_OBLIGATION_SECONDS=3600 ||
    fail 'the changed capacity verdict failed to page'
  # Keep the course pause in effect while its exempt task regains capacity.
  printf '1\nmax-load1 1000\n' > "$home/config/lane-capacity"
  rm -f -- "$state/occupied.meta" "$state/occupied-too.meta"
  : > "$queue"
  run_watch_until "$dir" "$state" good "$dir/spawn.log" 40 \
    FM_USAGE_PROFILE=off FM_OWNED_WAIT_SECS=900 FM_OBLIGATION_SECONDS=3600 ||
    fail "dispatch did not resume after capacity returned: $(cat "$dir/watch-run.out")"
  wait_ready_launch "$state"
  [ "$(grep -c '^good ' "$dir/spawn.log")" = 1 ] || fail 'recovery did not launch exactly once'
  pass 'unattended dispatch pages once per exact capacity cause, including with zero open lanes'
}

# The ready-work view is the only way queued work launches; a view that keeps
# failing must page a Firstmate fault, and a readable view launches the work.
# shellcheck disable=SC2030,SC2031 # The watcher variables belong to this fixture subshell.
test_failing_ready_view_pages_a_firstmate_fault() (
  local dir=$TMP_ROOT/ready-view home state queue holder now memo_owner probed retry
  mkdir -p "$dir"; make_home "$dir" only-good; home="$dir/home"; state="$home/state"; queue="$state/.wake-queue"
  fm_test_track_watcher_state "$state"
  date +%s > "$state/.cleanup-low-disk"; date +%s > "$state/.last-info-summary"
  export FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$home/config" FM_DIAGNOSTICS=0
  export FM_ROOT_OVERRIDE="$dir" FM_READY_STALL_SECS=0 FM_OBLIGATION_SECONDS=3600
  bash "$ROOT/bin/fm-tasks-axi.sh" update good --priority 0 >/dev/null || fail 'set first priority'
  bash "$ROOT/bin/fm-tasks-axi.sh" add later 'Second choice' --repo demo --priority 2 >/dev/null || fail 'add the next task'
  mkdir -p "$home/data/later"
  sed 's|fm/good|fm/later|' "$home/data/good/brief.md" > "$home/data/later/brief.md"
  local saved=(good "$dir/proj" --mode local-only --harness codex --model fixture)
  { printf '%s\n' "$dir/proj"; printf '%s\0' "${saved[@]}"; } > "$state/good.spawn-deferred"
  cp "$state/good.spawn-deferred" "$dir/saved-order"
  cat > "$dir/bin/fm-spawn.sh" <<'SH'
#!/usr/bin/env bash
set -e
tasks() { bash "$FM_ROOT_OVERRIDE/bin/fm-tasks-axi.sh" "$@"; }
tasks work dispatch-check --task "$1" --order-revision "$FM_WORK_DISPATCH_ORDER" >/dev/null
tasks start "$1" >/dev/null
printf '%s\n' "$*" >> "$FM_ROOT_OVERRIDE/spawn.log"
SH
  # Another change holding the work lock makes every read answer busy.
  python3 -c 'import fcntl, sys, time
f = open(sys.argv[1], "a"); fcntl.flock(f, fcntl.LOCK_EX); open(sys.argv[2], "w").close(); time.sleep(300)' \
    "$home/data/.work.lock" "$dir/lock-held" &
  holder=$!
  trap 'kill "$holder" 2>/dev/null || :; wait "$holder" 2>/dev/null || :' EXIT
  for _ in $(seq 1 50); do [ -e "$dir/lock-held" ] && break; sleep 0.1; done
  [ -e "$dir/lock-held" ] || { kill "$holder" 2>/dev/null; fail "fixture: work lock not held"; }
  . "$dir/bin/fm-watch.sh"
  wake() { :; }
  WATCHER_STAGE_OWNER=fixture
  # Taken before the pass: a loaded host can spend more than the retry delay after the read.
  now=$(date +%s)
  ready_work_tick rearm || fail 'the conflicting writer did not allow the poll to return'
  read -r memo_owner probed retry < "$state/.watch-ready-probe"
  [ "$memo_owner" = fixture ] && [ "$probed" -eq 0 ] && [ "$retry" -ge "$now" ] ||
    fail 'the busy reader did not schedule a prompt retry'
  printf 'fixture 0 0\n' > "$state/.watch-ready-probe"
  ready_work_tick rearm || fail 'the second busy receipt failed'
  [ "$(grep -c 'firstmate-fault:ready-work-view' "$queue")" -eq 1 ] || fail 'writer contention opened duplicate alarms'
  [ ! -e "$dir/spawn.log" ] || fail 'a candidate reached the launch boundary from the busy view'
  cmp -s "$dir/saved-order" "$state/good.spawn-deferred" || fail 'writer contention changed the saved invocation'
  grep -F 'FIRSTMATE FAULT' "$queue" | grep -F 'ready-work view has failed' | grep -Fq 'busy' ||
    fail "the fault does not name the failing view and its cause: $(grep -F 'FIRSTMATE FAULT' "$queue")"
  grep -Fq 'ready-work view unavailable: busy' "$state/.watch-triage.log" ||
    fail "the failure was not logged: $(tail -5 "$state/.watch-triage.log" 2>&1)"
  kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null || :
  trap - EXIT
  printf 'fixture 0 0\n' > "$state/.watch-ready-probe"
  ready_work_tick rearm || fail 'the first retry after the writer released failed'
  wait_ready_launch "$state"
  [ "$(head -n 1 "$dir/spawn.log")" = "${saved[*]}" ] || fail 'the first retry did not use the original invocation'
  [ ! -e "$state/good.spawn-deferred" ] || fail 'the recovered transition did not consume the saved order'
  printf 'fixture 0 0\n' > "$state/.watch-ready-probe"
  ready_work_tick rearm || fail 'the second recovered poll failed'
  wait_ready_launch "$state"
  [ "$(grep -c '^good ' "$dir/spawn.log")" -eq 1 ] || fail 'the first task was dispatched more than once'
  [ ! -e "$state/owned-waits/dispatch-view/ready-work-view" ] || fail 'a readable view kept the failure record'
  pass "a failing ready-work view pages a Firstmate fault with its cause and work launches once it reads again"
)

# A saved launch that can never be replayed must not hold the line forever.
test_unreplayable_deferral_is_dropped() {
  local dir=$TMP_ROOT/unreplayable-deferral home state
  mkdir -p "$dir"; make_home "$dir" only-good; home="$dir/home"; state="$home/state"
  fm_test_track_watcher_state "$state"
  date +%s > "$state/.cleanup-low-disk"; date +%s > "$state/.last-info-summary"
  { printf '%s\n' "$dir/missing-project"; printf '%s\0' good "$dir/missing-project" --mode local-only; } > "$state/good.spawn-deferred"
  printf '%s\n' 'load: 9.98 over its max-load1 8' > "$state/good.spawn-deferred.reason"
  # The drop wakes the primary, which ends this watcher turn; the next turn launches.
  run_watch_until "$dir" "$state" 'good' "$dir/spawn.log" 20 || :
  [ ! -e "$state/good.spawn-deferred" ] || fail "the unreplayable deferral was kept: $(cat "$dir/watch-run.out")"
  grep -q 'cannot be replayed (its project' "$state/.wake-queue" || fail "the primary was not told: $(cat "$state/.wake-queue" 2>/dev/null)"
  : > "$state/.wake-queue"  # the primary drained the notice
  grep -q 'good' "$dir/spawn.log" 2>/dev/null || run_watch_until "$dir" "$state" 'good' "$dir/spawn.log" 20 ||
    fail "the task did not launch from its brief after the drop: $(cat "$dir/watch-run.out")"
  pass "a saved launch that cannot be replayed is dropped and the task launches from its brief"
}

# A saved launch whose task left the queue is never retried, so the watcher
# drops it instead of probing ready work on every poll for it.
test_deferral_of_a_task_no_longer_queued_is_dropped() {
  local dir=$TMP_ROOT/stale-deferral home state
  mkdir -p "$dir"; make_home "$dir" only-good; home="$dir/home"; state="$home/state"
  fm_test_track_watcher_state "$state"
  date +%s > "$state/.cleanup-low-disk"; date +%s > "$state/.last-info-summary"
  { printf '%s\n' "$dir/proj"; printf '%s\0' gone "$dir/proj" --mode local-only; } > "$state/gone.spawn-deferred"
  printf '%s\n' 'load: 9.98 over its max-load1 8' > "$state/gone.spawn-deferred.reason"
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" add reviewed 'Awaiting the plan review' --repo demo --kind ship >/dev/null ||
    fail 'fixture: add work with a review prerequisite'
  mkdir -p "$home/data/reviewed"
  cp "$home/data/good/brief.md" "$home/data/reviewed/brief.md"
  printf '\n# Implementation dispatch\npending\n' >> "$home/data/reviewed/brief.md"
  { printf '%s\n' "$dir/proj"; printf '%s\0' reviewed "$dir/proj" --mode local-only; } > "$state/reviewed.spawn-deferred"
  cp "$state/reviewed.spawn-deferred" "$dir/expected"
  run_watch_until "$dir" "$state" 'good' "$dir/spawn.log" 20 ||
    fail "the queued task did not launch: $(cat "$dir/watch-run.out")"
  [ ! -e "$state/gone.spawn-deferred" ] && [ ! -e "$state/gone.spawn-deferred.reason" ] ||
    fail 'a deferral for a task no longer queued was kept'
  ! grep -q 'gone' "$dir/spawn.log" || fail 'the stale deferral was replayed'
  cmp -s "$dir/expected" "$state/reviewed.spawn-deferred" || fail 'the saved order was lost while plan review was pending'
  ! grep -q 'reviewed' "$dir/spawn.log" || fail 'the saved order was replayed before plan review'
  pass "a departed task loses its deferred launch while a task pending plan review keeps its original order"
}

# The general pause: nothing launches, replays or is reported while it stands;
# a timed pause lifts itself; resuming lets the same queued work launch.
test_general_pause_stops_automatic_dispatch() {
  local dir=$TMP_ROOT/pause home state out rc
  mkdir -p "$dir"; make_home "$dir" only-good; home="$dir/home"; state="$home/state"
  fm_test_track_watcher_state "$state"
  date +%s > "$state/.cleanup-low-disk"; date +%s > "$state/.last-info-summary"
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" add nobrief 'queued with no brief' --repo demo >/dev/null 2>&1 || fail "fixture: add nobrief"
  out=$(FM_HOME="$home" bash "$dir/bin/fm-autodispatch.sh" --pause --reason 'captain pause') || fail "pause was refused"
  assert_contains "$out" 'PAUSED' "pause must say it is on: $out"
  assert_contains "$(FM_HOME="$home" bash "$dir/bin/fm-autodispatch.sh" --status)" 'captain pause' "status must show the reason"
  rc=0; FM_HOME="$home" bash "$dir/bin/fm-autodispatch.sh" good >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 77 ] || fail "a paused autodispatch must exit 77, got $rc"
  printf '%s\n' "$dir/proj" > "$state/good.spawn-deferred"
  run_watch_until "$dir" "$state" 'good' "$dir/spawn.log" 5 FM_UNBRIEFED_GRACE_SECS=0 &&
    fail "the watcher launched or replayed work while paused: $(cat "$dir/spawn.log")"
  [ ! -s "$state/.wake-queue" ] || ! grep -Eq 'review and dispatch|launched automatically|automatic launch' "$state/.wake-queue" ||
    fail "the watcher reported ready work while paused: $(cat "$state/.wake-queue")"
  rm -f -- "$state/good.spawn-deferred"
  FM_HOME="$home" bash "$dir/bin/fm-autodispatch.sh" --pause --for 90m >/dev/null || fail "timed pause was refused"
  grep -Eq '^until=[1-9][0-9]+$' "$state/.autodispatch-paused" || fail "a timed pause must record its end"
  rc=0; FM_HOME="$home" bash "$dir/bin/fm-autodispatch.sh" --pause --for soon >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ] || fail "an unreadable --for must be refused (exit $rc)"
  printf 'since=1\nuntil=2\nreason=expired\n' > "$state/.autodispatch-paused"
  assert_contains "$(FM_HOME="$home" bash "$dir/bin/fm-autodispatch.sh" --status)" 'expired' "an expired pause must read as running"
  FM_HOME="$home" bash "$dir/bin/fm-autodispatch.sh" --pause >/dev/null || fail "pause again"
  FM_HOME="$home" bash "$dir/bin/fm-autodispatch.sh" --resume >/dev/null || fail "resume was refused"
  [ ! -e "$state/.autodispatch-paused" ] || fail "resume left the marker"
  run_watch_until "$dir" "$state" 'good' "$dir/spawn.log" 20 FM_UNBRIEFED_GRACE_SECS=0 ||
    fail "the queued work did not launch after resume: $(cat "$dir/watch-run.out")"
  pass "the general pause stops every automatic launch and report, expires on request, and resume restores dispatch"
}

test_watcher_continues_without_lanes() (
  local dir=$TMP_ROOT/continuation home state result ready_head before id
  local drain key seq old_head fingerprint generation order attempt branch result_branch=fm/review-result
  mkdir -p "$dir"; make_home "$dir"; home="$dir/home"; state="$home/state"
  fm_test_track_watcher_state "$state"
  date +%s > "$state/.cleanup-low-disk"; date +%s > "$state/.last-info-summary"
  # This fixture intentionally confines its environment to the test subshell.
  # shellcheck disable=SC2030,SC2031
  export FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data"
  export GIT_ALLOW_PROTOCOL=file
  for id in result validating prepare; do
    bash "$ROOT/bin/fm-tasks-axi.sh" add "$id" "$id work" --repo demo >/dev/null || fail "fixture: add $id"
  done
  bash "$ROOT/bin/fm-tasks-axi.sh" add dependent 'Wait for validation' --repo demo --priority 0 --blocked-by validating >/dev/null || fail "fixture: add dependent"
  for id in result validating; do
    bash "$ROOT/bin/fm-tasks-axi.sh" start "$id" >/dev/null || fail "fixture: start $id"
    mkdir -p "$home/data/$id"
    printf '# Legacy brief\n' > "$home/data/$id/brief.md"
  done
  cat > "$home/data/result/brief.md" <<'BRIEF'
# Task
## Captain's intent
Deliver the approved file.

## Captain's requirements
1. Deliver the approved file.
BRIEF
  printf '%s\n' '{"requirements":[{"text":"Deliver the approved file.","status":"fulfilled","evidence":"Verified against the approved fixture."}]}' \
    > "$home/data/result/acceptance.json"
  fm_git_identity
  git -C "$dir/proj" init -q -b main
  git -C "$dir/proj" commit -qm base --allow-empty
  git -C "$dir/proj" switch -qc "$result_branch"
  printf '%s\n' approved > "$dir/proj/result"
  git -C "$dir/proj" add result
  git -C "$dir/proj" commit -qm result
  ready_head=$(git -C "$dir/proj" rev-parse HEAD)
  git clone -q --local "$dir/proj" "$dir/copy"
  git -C "$dir/proj" switch -q main
  before=$(git -C "$dir/proj" rev-parse HEAD)
  for id in result validating; do
    branch=fm/$id
    [ "$id" != result ] || branch=$result_branch
    printf 'kind=ship\nmode=local-only\nproject=%s\nworktree=%s\nbranch=%s\nyolo=on\n' \
      "$dir/proj" "$dir/copy" "$branch" > "$state/$id.meta"
  done
  printf 'done: ready in branch %s\n' "$result_branch" > "$state/result.status"
  printf 'paused: existing validation is running\n' > "$state/validating.status"
  printf '%s\n' '{"request":{"id":"approved-work","label":"Approved work","project":"demo"}}' > "$dir/presentation.json"
  bash "$ROOT/bin/fm-tasks-axi.sh" presentation result --presentation-file "$dir/presentation.json" >/dev/null ||
    fail "fixture: link the result to its request"
  result=$(bash "$dir/bin/fm-capacity.sh" --json | jq -r '.verdict.free_lanes')
  [ "$result" = 0 ] || fail "fixture did not fill the lanes"

  run_continuation_watch "$dir" "$state" 'result (review it before new dispatch'
  key="ready-work:primary:result:result:$ready_head"
  [ "$(awk -F '\t' '$4 ~ /^ready-work:primary:/ {print $4}' "$state/.wake-queue")" = "$key" ] ||
    fail "the ready local result did not reach the primary on its own"
  mkdir "$dir/branch-state"
  awk -F '\t' '$4 ~ /^ready-work:primary:/ ' "$state/.wake-queue" > "$dir/branch-state/.wake-queue"
  FM_STATE_OVERRIDE="$dir/branch-state" node "$dir/bin/fm-branch-dispatch.mjs" scope --afk |
    grep -Fx 'rows=' >/dev/null || fail "optional supervision claimed a primary obligation"
  ! grep -F 'ready work for the primary:' "$state/.wake-queue" | grep -Eq ' (dependent|validating|held|prepare) \(' ||
    fail "a blocked task or live validation was marked ready"
  [ ! -e "$dir/spawn.log" ] || fail "watcher launched a worker without lanes"
  [ "$(git -C "$dir/proj" rev-parse HEAD)" = "$before" ] || fail "watcher bypassed the primary merge gate"

  append_wake "$state" check fixture:after-first 'first notice after the result'
  append_wake "$state" check fixture:after-second 'second notice after the result'
  drain="$dir/bin/fm-wake-drain.sh"
  seq=$(awk -F '\t' -v key="$key" '$4 == key {print $2}' "$state/.wake-queue")
  fingerprint=$("$drain" --fingerprint-row "$seq" check "$key") || fail 'cannot fingerprint the selected result'
  "$drain" --select "$seq" check "$key" --fingerprint "$fingerprint" > "$dir/selected" 2> "$dir/receipt" ||
    fail 'cannot present the explicitly selected result'
  generation=$(awk '/^WAKE_ACK_REQUIRED:/ && $(NF-1) == "--fingerprint" { print $(NF-2) }' "$dir/receipt")
  [ -n "$generation" ] || fail 'the selection did not issue an acknowledgement receipt'
  awk -F '\t' -v seq="$seq" '$2 == seq' "$state/.wake-queue" | cmp -s - "$dir/selected" ||
    fail 'the selection did not show the fingerprinted bytes'
  cp "$state/.wake-queue" "$dir/original-queue"

  old_head=$ready_head
  git -C "$dir/proj" switch -q "$result_branch" || fail 'cannot check out the result branch'
  git -C "$dir/proj" commit -qm 'revised result' --allow-empty || fail 'cannot revise the result branch'
  ready_head=$(git -C "$dir/proj" rev-parse HEAD)
  git -C "$dir/copy" fetch -q "$dir/proj" "$result_branch" || fail 'cannot fetch the revised result'
  git -C "$dir/copy" merge -q --ff-only FETCH_HEAD || fail 'cannot synchronize the worker copy'
  git -C "$dir/proj" switch -q main || fail 'cannot restore the default checkout'
  [ "$old_head" != "$ready_head" ] || fail 'fixture did not change candidates'

  for attempt in first retry; do
    "$drain" > "$dir/drained" 2> "$dir/drain.err" || fail "ordinary drain failed on $attempt"
    order=$(awk -F '\t' -v seq="$seq" '
      $2 == seq && $3 == "check" {print "result"}
      $4 == "fixture:after-first" {print "after-first"}
      $4 == "fixture:after-second" {print "after-second"}
    ' "$dir/drained")
    [ "$order" = $'result\nafter-first\nafter-second' ] || fail "ordinary drain changed the queue order on $attempt"
    result=$(awk -F '\t' -v seq="$seq" '$2 == seq && $3 == "check"' "$dir/drained")
    [[ "$result" == *"$result_branch"*"$ready_head"* && "$result" != *"$old_head"* ]] ||
      fail "ordinary drain showed a stale candidate on $attempt: $result"
    cmp -s "$state/.wake-queue" "$dir/original-queue" || fail 'ordinary drain changed the stored notices'
  done
  "$drain" --ack "$seq" --recovery-generation "$generation" --fingerprint "$fingerprint" >/dev/null 2>&1 ||
    fail 'the original selection receipt did not acknowledge its stored row after the revision'
  awk -F '\t' -v seq="$seq" '$2 != seq' "$dir/original-queue" | cmp -s - "$state/.wake-queue" ||
    fail 'the selection acknowledgement changed other rows'
  pass "ordinary presentation and replay show the live result branch without changing wake order or the selection receipt"

  # The observer can see a new tip immediately. The delivery owner needs a
  # fresh done event to issue a ready-head receipt for the revised result.
  printf 'done [at=%s]: ready in branch %s\n' "$(date +%s)" "$result_branch" >> "$state/result.status"
  # Act as the fixture's primary, with the approved, validated branch, through
  # the same local merge owner the wake identifies.
  FM_ROOT_OVERRIDE="$dir" bash "$dir/bin/fm-merge-local.sh" result > "$dir/merge.out" 2>&1 ||
    fail "primary could not land the approved branch: $(cat "$dir/merge.out")"
  [ "$(git -C "$dir/proj" rev-parse HEAD)" = "$ready_head" ] || fail "the authorized result did not land"
  result=$(bash "$ROOT/bin/fm-tasks-axi.sh" presentation result --json) ||
    fail "could not read the presentation after landing: $result"
  jq -e --arg head "$ready_head" '.presentation.request.id == "approved-work" and .lifecycle.gates.integrated.head == $head' \
    <<< "$result" >/dev/null || fail "landed head and approved request were not reconciled together: $result"
  [ "$(cat "$state/validating.status")" = 'paused: existing validation is running' ] || fail "existing validation was changed"
  [ ! -e "$dir/spawn.log" ] || fail "a worker was launched during the zero-lane replay"
  pass "watcher routes and integrates ready results without lanes, preserving holds and running validation"
)

run_continuation_watch() {
  local dir=$1 state=$2 expected=$3 observation=${4:-$2/.wake-queue} child i
  PATH="$dir/fakebin:$PATH" FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=600 FM_DIAGNOSTICS=0 \
    bash "$dir/bin/fm-watch.sh" > "$dir/continuation.out" 2>&1 &
  # shellcheck disable=SC2031 # $! belongs to the watcher launched above in this shell.
  child=$!
  for ((i=0; i<600; i++)); do
    grep -Fq -- "$expected" "$observation" 2>/dev/null && break
    kill -0 "$child" 2>/dev/null || break
    sleep 0.1
  done
  kill -TERM "$child" 2>/dev/null || true
  wait_for_exit "$child" 100 || true
  grep -Fq -- "$expected" "$observation" || fail "missing watcher observation: $expected; $(cat "$dir/continuation.out" "$observation" 2>/dev/null)"
}

test_watcher_classifies_cpu_deferral() (
  local dir=$TMP_ROOT/cpu home="$TMP_ROOT/cpu/home" state="$TMP_ROOT/cpu/home/state"
  mkdir -p "$dir"
  make_home "$dir" only-good
  fm_test_track_watcher_state "$state"
  printf '2\nmax-load5-per-core 4\n' > "$home/config/lane-capacity"
  printf 'Dispatch CPU: heavy\n' >> "$home/data/good/brief.md"
  printf '%s\n' "$dir/proj" > "$state/good.spawn-deferred"
  printf '#!/bin/sh\necho Darwin\n' > "$dir/fakebin/uname"
  printf '#!/bin/sh\necho 4\n' > "$dir/fakebin/getconf"
  cat > "$dir/fakebin/sysctl" <<'SH'
#!/bin/sh
[ "$2" = vm.loadavg ] && echo '{ 32.00 30.00 18.00 }'
SH
  chmod +x "$dir/fakebin/"{uname,getconf,sysctl}
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$home/config" \
    run_continuation_watch "$dir" "$state" 'cpu: sustained load 30.00 on 4 cores' "$state/good.spawn-deferred.reason"
  assert_grep '[cpu-admission] cpu: sustained load' "$state/good.spawn-deferred.reason" 'the CPU deferral lacks its detector class'
  [ ! -e "$dir/spawn.log" ] || fail 'CPU classification unexpectedly bypassed admission'
  pass 'watcher records the CPU class from the admission owner'
)

# A deferred launch that takes minutes under load must not stop the watcher's
# liveness beacon, which the Stop hook reads as "the watcher is dead".
test_deferred_spawn_keeps_the_beacon_alive() (
  local dir=$TMP_ROOT/slow-spawn home="$TMP_ROOT/slow-spawn/home" state="$TMP_ROOT/slow-spawn/home/state" child i
  mkdir -p "$dir"
  make_home "$dir" only-good
  fm_test_track_watcher_state "$state"
  date +%s > "$state/.cleanup-low-disk"; date +%s > "$state/.last-info-summary"
  cat > "$dir/bin/fm-spawn.sh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$dir/spawn.log"
for ((i=0; i<1800; i++)); do
  [ -e "$dir/release" ] && break
  sleep 0.1
done
touch "$dir/spawn.done"
exit 0
SH
  printf '%s\n' "$dir/proj" > "$state/good.spawn-deferred"
  printf '%s\0' good "$dir/proj" --mode local-only >> "$state/good.spawn-deferred"
  PATH="$dir/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=600 FM_DIAGNOSTICS=0 \
    bash "$dir/bin/fm-watch.sh" > "$dir/watch.out" 2>&1 &
  # shellcheck disable=SC2031 # $! belongs to the watcher launched above in this shell.
  child=$!
  for ((i=0; i<600; i++)); do
    [ -s "$dir/spawn.log" ] && break
    kill -0 "$child" 2>/dev/null || break
    sleep 0.1
  done
  [ -s "$dir/spawn.log" ] || fail "the watcher never replayed the deferred launch: $(cat "$dir/watch.out")"
  touch "$dir/beacon-check"
  for ((i=0; i<600; i++)); do
    [ "$state/.last-watcher-beat" -nt "$dir/beacon-check" ] && break
    [ ! -e "$dir/spawn.done" ] || break
    sleep 0.1
  done
  [ ! -e "$dir/spawn.done" ] || fail "fixture: the slow launch ended before the beacon advanced"
  [ "$state/.last-watcher-beat" -nt "$dir/beacon-check" ] || fail "the beacon did not advance while the deferred launch ran"
  touch "$dir/release"
  for ((i=0; i<600; i++)); do
    grep -Fq 'launched deferred task good' "$state/.wake-queue" 2>/dev/null && break
    sleep 0.1
  done
  kill -TERM "$child" 2>/dev/null || true
  wait_for_exit "$child" 100 || true
  grep -Fq 'launched deferred task good' "$state/.wake-queue" || fail "the launch result never reached the wake queue: $(cat "$state/.wake-queue" "$dir/watch.out" 2>&1)"
  [ "$(wc -l < "$dir/spawn.log")" -eq 1 ] || fail "the deferred launch ran more than once"
  pass "a slow deferred launch runs beside the watcher without stopping its beacon"
)

# A deferred replay can meet another task-set lock after capacity clears.
test_deferred_spawn_survives_lock_contention() (
  local dir="$TMP_ROOT/deferred-lock" home="$TMP_ROOT/deferred-lock/home" state="$TMP_ROOT/deferred-lock/home/state" child i
  mkdir -p "$dir"
  make_home "$dir" only-good
  fm_test_track_watcher_state "$state"
  date +%s > "$state/.cleanup-low-disk"; date +%s > "$state/.last-info-summary"
  cat > "$dir/bin/fm-spawn.sh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\${FM_AUTODISPATCH:-0}" >> "$dir/attempts"
if [ ! -e "$dir/release" ]; then
  [ "\${FM_AUTODISPATCH:-0}" = 1 ] || { echo 'error: this home task set is locked by another spawn' >&2; exit 1; }
  printf '%s\n' "$dir/lock" > "$state/.autodispatch-lock-good"
  exit 76
fi
printf 'kind=ship\n' > "$state/good.meta"
SH
  chmod +x "$dir/bin/fm-spawn.sh"
  printf '%s\n' "$dir/proj" > "$state/good.spawn-deferred"
  printf '%s\0' good "$dir/proj" --mode local-only >> "$state/good.spawn-deferred"
  PATH="$dir/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$home/config" \
    FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=600 FM_DIAGNOSTICS=0 \
    bash "$dir/bin/fm-watch.sh" > "$dir/watch.out" 2>&1 &
  # shellcheck disable=SC2031 # $! belongs to the watcher launched above in this shell.
  child=$!
  trap '[ -z "$child" ] || { kill -TERM "$child" 2>/dev/null || true; wait_for_exit "$child" 100 || true; }' EXIT
  for ((i=0; i<600; i++)); do
    [ ! -s "$dir/attempts" ] || break
    kill -0 "$child" 2>/dev/null || break
    sleep 0.1
  done
  [ -s "$dir/attempts" ] || fail 'deferred spawn was not attempted'
  for ((i=0; i<600; i++)); do
    [ ! -e "$state/.spawn-retry.pid" ] || ! kill -0 "$(cat "$state/.spawn-retry.pid")" 2>/dev/null || { sleep 0.1; continue; }
    break
  done
  [ -f "$state/good.spawn-deferred" ] || fail 'lock contention lost the deferred launch'
  touch "$dir/release"
  for ((i=0; i<600; i++)); do
    [ ! -f "$state/good.meta" ] || break
    kill -0 "$child" 2>/dev/null || break
    sleep 0.1
  done
  kill -TERM "$child" 2>/dev/null || true
  wait_for_exit "$child" 100 || true
  child=
  [ -f "$state/good.meta" ] || fail 'deferred launch did not retry after the lock cleared'
  pass 'a deferred launch survives task-set contention and retries'
)

test_failing_deferred_replays_page_the_held_line() (
  local dir="$TMP_ROOT/replay-stall" home="$TMP_ROOT/replay-stall/home"
  local state="$home/state" queue="$home/state/.wake-queue" log="$home/state/.watch-triage.log"
  local attempt rc i
  mkdir -p "$dir"
  make_home "$dir" only-good
  fm_test_track_watcher_state "$state"
  # Keep the home overrides inside this test's subshell.
  # shellcheck disable=SC2030,SC2031
  export FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$home/config" FM_DIAGNOSTICS=0
  bash "$ROOT/bin/fm-tasks-axi.sh" update good --priority 0 >/dev/null || fail 'fixture: prioritize good'
  bash "$ROOT/bin/fm-tasks-axi.sh" add behind 'Ready behind the replay' --repo demo --kind ship --priority 2 >/dev/null ||
    fail 'fixture: add behind'
  mkdir -p "$home/data/behind"
  sed 's|fm/good|fm/behind|' "$home/data/good/brief.md" > "$home/data/behind/brief.md"
  # Keep the legacy capacity wait and exact saved invocation from before the update.
  { printf '%s\n' "$dir/proj"; printf '%s\0' good "$dir/proj" --mode local-only; } > "$dir/saved"
  cp "$dir/saved" "$state/good.spawn-deferred"
  printf 'capacity\tcapacity\tadmitted-under-reservation\t1-1\t0\t0\told load refusal\n' > "$dir/old-wait"
  cp "$dir/old-wait" "$state/good.dispatch-wait"
  cat > "$dir/bin/fm-spawn.sh" <<'SH'
#!/usr/bin/env bash
state="$FM_STATE_OVERRIDE"
dir="${FM_HOME%/home}"
if [ "$1" != good ] || [ "${FM_SPAWN_DEFERRED_RETRY:-0}" != 1 ]; then
  echo "$1" >> "$dir/unexpected-launch"
  exit 1
fi
read -r attempt rc < "$dir/next"
mkdir "$state/.spawn-good.lock" || exit 1
printf '%s\n' "$$" > "$state/.spawn-good.lock/pid"
trap 'rm -f -- "$state/.spawn-good.lock/pid"; rmdir "$state/.spawn-good.lock"' EXIT
printf '%s\n' "$attempt" >> "$dir/attempts"
for ((i=0; i<1800; i++)); do
  [ ! -e "$dir/finish-$attempt" ] || break
  sleep 0.1
done
[ -e "$dir/finish-$attempt" ] || exit 124
if [ "$rc" = 0 ]; then
  printf 'kind=ship\n' > "$state/good.meta"
  echo 'note: admitted'
  exit 0
fi
if [ "$attempt" = 6 ]; then
  printf '%s\n' '{"state":"rejected","code":"dispatch_order_changed"}' 'cleanup: closed endpoint' >&2
else
  printf 'note: staging saved launch\nerror: replay %s failed on attempt %s\nerror: cleanup also failed\n' "$rc" "$attempt" >&2
fi
exit "$rc"
SH
  chmod +x "$dir/bin/fm-spawn.sh"
  trap 'touch "$dir"/finish-{1,2,3,4,5,6,7}; settle_ready_launch "$state" || :' EXIT
  . "$dir/bin/fm-watch.sh"
  wake() { :; }

  FM_READY_STALL_SECS=3600
  attempt=0
  for rc in 75 75 76 76 78 78 0; do
    attempt=$((attempt + 1))
    printf '%s %s\n' "$attempt" "$rc" > "$dir/next"
    ready_work_tick || fail 'the watcher could not start or collect a replay'
    for ((i=0; i<600; i++)); do
      grep -Fxq "$attempt" "$dir/attempts" 2>/dev/null && break
      sleep 0.1
    done
    grep -Fxq "$attempt" "$dir/attempts" || fail "the saved launch did not reach attempt $attempt"
    if [ "$attempt" -eq 2 ]; then
      ready_work_tick || fail 'the live replay stopped the watcher pass'
      [ -f "$state/owned-waits/dispatch/behind" ] || fail 'a live replay prevented the follower from accruing stall time'
      [ ! -s "$queue" ] || fail "the stall threshold was bypassed: $(cat "$queue")"
    fi
    if [ "$attempt" -eq 7 ]; then
      FM_READY_STALL_SECS=0
      ready_work_tick || fail 'the watcher could not page the held line'
      grep -F 'firstmate-fault:ready-stall' "$queue" | grep -F 'behind (' |
        grep -Fq 'waiting behind good: exit 78; {"state":"rejected","code":"dispatch_order_changed"}' ||
        fail "the follower did not page with the blocking replay's cause: $(cat "$queue" 2>/dev/null)"
      ready_work_tick || fail 'the watcher could not repeat the stall scan'
      [ "$(grep -F 'firstmate-fault:ready-stall' "$queue" | grep -c -F 'behind (')" -eq 1 ] || fail 'the same stall paged twice'
    fi
    touch "$dir/finish-$attempt"
    wait_ready_launch "$state"
  done
  cmp -s "$dir/old-wait" "$state/good.dispatch-wait" || fail 'replay telemetry replaced the native admission wait'
  [ ! -e "$dir/unexpected-launch" ] || fail 'a follower overtook the saved launch'
  FM_READY_STALL_SECS=3600
  ready_work_tick || fail 'the watcher could not collect the successful replay'
  wait_ready_launch "$state"
  [ ! -e "$state/good.spawn-deferred" ] || fail 'the successful replay left the saved request queued'
  assert_grep 'launched deferred task good' "$queue" 'the success wake disappeared'
  [ "$(grep -c 'deferred launch replay of good: exit ' "$log")" -eq 7 ] ||
    fail "the watcher did not log every outcome: $(cat "$log" 2>/dev/null)"
  for rc in 75 76; do
    [ "$(grep -c "exit $rc; error: replay $rc failed on attempt " "$log")" -eq 2 ] ||
      fail "the watcher did not log both exits $rc with the first error"
  done
  assert_grep 'exit 78; error: replay 78 failed on attempt 5' "$log" 'the first exit 78 lost its error'
  assert_grep 'exit 78; {"state":"rejected","code":"dispatch_order_changed"}' "$log" 'cleanup hid the dispatch refusal'
  assert_grep 'deferred launch replay of good: exit 0' "$log" 'the successful replay was not recorded'
  pass 'repeated deferred replay failures are recorded and page one stall for the held line'
)

test_saved_dispatch_uses_live_admission() (
  local shape=${1:-project} dir="$TMP_ROOT/saved-dispatch-${1:-project}" home state id attempt pid pin scratch marker rejected order
  local pin_a=1111111111111111111111111111111111111111 pin_b=2222222222222222222222222222222222222222
  home="$dir/home"; state="$home/state"
  mkdir -p "$home/config" "$home/data" "$state" "$dir/bin" "$dir/project"
  printf '2\nmax-load1 8\n' > "$home/config/lane-capacity"
  printf '123\nFixture pause\nretry-1a\nretry-051\n' > "$state/.pause-general"
  cp "$state/.pause-general" "$dir/pause-before"
  cat > "$dir/bin/fm-tasks-axi.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' '{"tasks":[{"id":"retry-1a","state":"queued"},{"id":"retry-051","state":"queued"},{"id":"held-retry","state":"queued"},{"id":"ordinary","state":"queued"}]}'
SH
  cat > "$dir/bin/fm-capacity.sh" <<'SH'
#!/usr/bin/env bash
case "$1" in
  --json) printf '%s\n' '{"verdict":{"admit":false,"free_lanes":0,"reasons":["fixture bulk sample"]}}' ;;
  --admit) exit "$(cat "$FM_HOME/probe-exit" 2>/dev/null || echo 0)" ;;
  --admit-notice) exit 75 ;;
esac
SH
  cat > "$dir/bin/fm-spawn.sh" <<'SH'
#!/usr/bin/env bash
set -eu
id=$1
[ "${FM_SPAWN_DEFERRED_RETRY:-0}" = 1 ] || exit 1
state="$FM_HOME/state"
dir="${FM_HOME%/home}"
project=$2
installation=0
[ "$1" != --scout ] || id=$2
if [ "$1" = --scout ] || [ "$2" = --scout ]; then
  installation=1
  project="$FM_HOME/data/$id/work"
fi
{ printf '%s\n' "$project"; printf '%s\0' "$@"; } | cmp -s "$dir/$id.before" - || exit 1
printf '%s\n' "$id" >> "$dir/attempts"
rc=$(cat "$dir/outcome")
if [ "$installation" -eq 1 ] && [ "$rc" -eq 75 ]; then
  printf 'capacity\tcapacity\tadmitted-under-reservation\t1-1\t0\t0\tFixture denied under reservation.\n' \
    > "$state/$id.dispatch-wait"
fi
[ "$rc" -eq 0 ] || exit "$rc"
printf 'kind=ship\n' > "$state/$id.meta"
SH
  chmod +x "$dir/bin/fm-spawn.sh"
  for id in retry-1a retry-051 held-retry ordinary; do
    mkdir -p "$home/data/$id"
    touch "$home/data/$id/brief.md"
  done
  for id in retry-1a retry-051 held-retry; do
    [ "$id" = retry-1a ] && pin=$pin_a || pin=$pin_b
    { printf '%s\n' "$dir/project"; printf '%s\0' "$id" "$dir/project" --mode local-only --local-base-commit "$pin"; } > "$state/$id.spawn-deferred"
    cp "$state/$id.spawn-deferred" "$dir/$id.before"
  done
  tick_saved_dispatch() {
    local poll
    FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$home/config" bash -c '
      . "$1/bin/fm-watch.sh"
      SCRIPT_DIR="$2/bin"
      wake() { :; }
      ready_work_tick
    ' _ "$ROOT" "$dir"
    if [ -s "$state/.spawn-retry.pid" ]; then
      pid=$(cat "$state/.spawn-retry.pid")
      for ((poll=0; poll<300; poll++)); do
        is_live_non_zombie "$pid" || break
        sleep 0.1
      done
      ! is_live_non_zombie "$pid" || fail 'the replay did not finish'
    fi
  }
  if [ "$shape" = installation ]; then
    scratch="$home/data/retry-1a/work"
    marker="$state/retry-1a.spawn-deferred"
    ln -s "$ROOT/bin/fm-installation-scout-scope.cjs" "$dir/bin/fm-installation-scout-scope.cjs"
    printf '%s\n' 'This is a SCOUT task: deliver findings in the task record.' 'Installation audit: read-only' \
      > "$home/data/retry-1a/brief.md"
    local -a installation_argv
    for order in id-first option-first resume-lock; do
      case "$order" in
        id-first) installation_argv=(retry-1a --scout) ;;
        option-first) installation_argv=(--scout retry-1a) ;;
        resume-lock) installation_argv=(retry-1a --scout --herdr-resume-lock-wait) ;;
      esac
      installation_argv+=(--installation --harness claude --model opus --effort high)
      { printf '%s\n' "$scratch"; printf '%s\0' "${installation_argv[@]}"; } > "$dir/retry-1a.before"
      cp "$dir/retry-1a.before" "$marker"
      printf '75\n' > "$dir/outcome"
      tick_saved_dispatch || fail "the $order installation replay could not ask the launcher for admission"
      [ -s "$dir/attempts" ] && [ "$(cat "$dir/attempts")" = retry-1a ] ||
        fail "the $order installation scout did not reach admission with its scratch absent"
      cmp -s "$marker" "$dir/retry-1a.before" || fail "denial changed the $order installation arguments"
      [ ! -e "$scratch" ] && [ ! -e "$state/retry-1a.meta" ] || fail 'denial created an installation worker'
      : > "$dir/attempts"
      rm -f -- "$state/retry-1a.dispatch-wait" "$state/.spawn-retry.pid"
    done
    for rejected in foreign manifest symlink wrong-kind truncated duplicate-id value-as-id ship-mode unknown-option; do
      cp "$dir/retry-1a.before" "$marker"
      case "$rejected" in
        foreign) { printf '%s\n' "$dir/project"; printf '%s\0' "${installation_argv[@]}"; } > "$marker" ;;
        manifest) touch "$home/data/retry-1a/host-paths" ;;
        symlink) ln -s "$dir/project" "$scratch" ;;
        wrong-kind) { printf '%s\n' "$scratch"; printf '%s\0' --host "${installation_argv[@]}"; } > "$marker" ;;
        truncated) printf '%s' --backend >> "$marker" ;;
        duplicate-id) printf '%s\0' retry-1a >> "$marker" ;;
        value-as-id) { printf '%s\n' "$scratch"; printf '%s\0' --scout --installation --model retry-1a; } > "$marker" ;;
        ship-mode) printf '%s\0' --mode local-only >> "$marker" ;;
        unknown-option) printf '%s\0' --unrecognized-scout-option >> "$marker" ;;
      esac
      printf '0\n' > "$dir/outcome"
      : > "$state/.wake-queue"
      tick_saved_dispatch || fail "the $rejected marker corrupted the watcher pass"
      # A rejected invocation is never replayed. It is dropped with a notice
      # instead of holding the line, and the task launches from its brief.
      [ ! -s "$dir/attempts" ] || fail "the $rejected installation marker was replayed"
      [ ! -e "$marker" ] && [ ! -e "$marker.reason" ] || fail "the $rejected installation marker was kept to hold the line"
      grep -F 'saved launch of retry-1a cannot be replayed' "$state/.wake-queue" >/dev/null ||
        fail "dropping the $rejected installation marker was not reported: $(cat "$state/.wake-queue")"
      : > "$state/.wake-queue"
      rm -f -- "$scratch" "$home/data/retry-1a/host-paths"
    done
    cp "$dir/retry-1a.before" "$marker"
    [ ! -e "$scratch" ] || fail 'the scout scratch already exists before admission'
  fi
  # A saved invocation asks the spawner itself for its reserved admission
  # (0834911a); no separate capacity probe gates or delays its replay.
  for attempt in 75 76 0; do
    printf '%s\n' "$attempt" > "$dir/outcome"
    tick_saved_dispatch || fail 'the ready-work tick failed'
    [ -s "$dir/attempts" ] || fail 'the notice margin or bulk snapshot hid a live retry'
    [ "$(tail -n 1 "$dir/attempts")" = retry-1a ] || fail 'a lower-priority lane overtook the first retry'
    if [ "$attempt" != 0 ]; then
      cmp -s "$dir/retry-1a.before" "$state/retry-1a.spawn-deferred" || fail 'denial or reservation contention changed the invocation'
      [ ! -s "$state/.wake-queue" ] || fail 'an unadmitted retry announced recovery'
    fi
  done
  tick_saved_dispatch || fail 'the distinct 051 retry did not run'
  tick_saved_dispatch || fail 'the second successful result was not collected'
  printf 'retry-1a\nretry-1a\nretry-1a\nretry-051\n' | cmp -s "$dir/attempts" - ||
    fail 'a retry was duplicated or the saved order changed'
  [ "$(grep -c 'launched deferred task retry-' "$state/.wake-queue")" -eq 2 ] ||
    fail 'expected one wake per admitted launch'
  cmp -s "$dir/held-retry.before" "$state/held-retry.spawn-deferred" || fail 'the watcher touched a covered lane'
  cmp -s "$dir/pause-before" "$state/.pause-general" || fail 'the watcher changed the pause'
  pass 'the watcher replays distinct eligible invocations in order and reports only admitted launches'
)

test_slow_completion_allows_ready_work() (
  local dir="$TMP_ROOT/slow-completion" home state child i stamp id pin
  mkdir -p "$dir"
  make_home "$dir" only-good
  home="$dir/home"; state="$home/state"
  fm_test_track_watcher_state "$state"
  # This fixture intentionally confines the home overrides to its subshell.
  # shellcheck disable=SC2030,SC2031
  export FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$home/config"
  export FM_TEST_COMPLETION_DIR="$dir"
  bash "$ROOT/bin/fm-tasks-axi.sh" update good --priority 0 >/dev/null || fail 'fixture: head priority'
  bash "$ROOT/bin/fm-tasks-axi.sh" add later 'Later retry' --repo demo >/dev/null || fail 'fixture: later retry'
  bash "$ROOT/bin/fm-tasks-axi.sh" add no-brief 'Needs a brief' --repo demo >/dev/null || fail 'fixture: ready work'
  mkdir -p "$home/data/later"
  cp "$home/data/good/brief.md" "$home/data/later/brief.md"
  printf '123\nFixture pause\ngood\nlater\nno-brief\nclosing\n' > "$state/.pause-general"
  cp "$state/.pause-general" "$dir/pause-before"
  printf 'kind=host\nbackend=tmux\nspawn_gen=fixture-close\n' > "$state/closing.meta"
  printf 'park_phase=parked\n' > "$state/closing.parked"
  printf 'done: fixture complete\n' > "$state/closing.status"
  for id in good later; do
    pin=1111111111111111111111111111111111111111
    [ "$id" != later ] || pin=2222222222222222222222222222222222222222
    { printf '%s\n' "$dir/proj"; printf '%s\0' "$id" "$dir/proj" --mode local-only --local-base-commit "$pin"; } > "$state/$id.spawn-deferred"
    cp "$state/$id.spawn-deferred" "$dir/$id.before"
  done

  # Protect the existing rows through the real actor grant and general pause.
  stamp=$(date +%s)
  printf '%s\t18721\tcheck\tworker-idle:held\tcheck: held\n%s\t18722\tcheck\tbranch-owned\tcheck: reserved for the branch\n' \
    "$stamp" "$stamp" > "$state/.wake-queue"
  printf '18722\n' > "$state/.wake-queue.seq"
  cp "$state/.wake-queue" "$dir/queue-before"
  bash "$ROOT/bin/fm-wake-grant.sh" activate "$$" completion-fixture || fail 'fixture: grant owner'
  bash "$ROOT/bin/fm-wake-grant.sh" publish completion-fixture 18722 || fail 'fixture: granted row'
  cp "$state/.branch-eligible-owner" "$dir/owner-before"
  cp "$state/.branch-eligible-rows" "$dir/grant-before"
  date +%s > "$state/.cleanup-low-disk"; date +%s > "$state/.last-info-summary"
  cat > "$dir/bin/fm-pause-general.sh" <<'SH'
#!/usr/bin/env bash
[ "$1" = --settle ]
SH
  cat > "$dir/bin/fm-lavish-watch.sh" <<'SH'
#!/usr/bin/env bash
case "$1" in owned|scan) exit 0 ;; *) exit 1 ;; esac
SH
  cat > "$dir/bin/fm-teardown.sh" <<'SH'
#!/usr/bin/env bash
set -eu
d=$FM_TEST_COMPLETION_DIR
[ "$1" = closing ] || exit 2
printf '%s\n' "$$" >> "$d/completion-started"
for ((i=0; i<1800; i++)); do
  [ -d "$d" ] || exit 1
  if [ -e "$d/release" ]; then
    rm -f -- "$FM_STATE_OVERRIDE/closing.meta"
    : > "$d/completion-ended"
    exit 0
  fi
  sleep 0.1
done
exit 1
SH
  cat > "$dir/bin/fm-capacity.sh" <<'SH'
#!/usr/bin/env bash
d=$FM_TEST_COMPLETION_DIR
case "$1" in
  --admit)
    [ -e "$d/admit" ] || exit 75
    case "${3:-}" in */good/brief.md) [ ! -e "$d/replayed" ] || exit 75 ;; esac ;;
  --json)
    if [ -e "$d/admit" ]; then printf '%s\n' '{"verdict":{"admit":true,"free_lanes":1}}';
    else printf '%s\n' '{"verdict":{"admit":false,"free_lanes":0}}'; fi ;;
esac
SH
  cat > "$dir/bin/fm-spawn.sh" <<'SH'
#!/usr/bin/env bash
set -eu
d=$FM_TEST_COMPLETION_DIR
[ "${FM_SPAWN_DEFERRED_RETRY:-0}" = 1 ] || exit 2
printf '%s\n' "$1" >> "$d/attempts"
{ printf '%s\n' "$2"; printf '%s\0' "$@"; } | cmp -s "$d/$1.before" - || exit 2
: > "$d/replayed"
exit 75
SH
  chmod +x "$dir/bin/"{fm-pause-general,fm-lavish-watch,fm-teardown,fm-capacity,fm-spawn}.sh
  PATH="$dir/fakebin:$PATH" FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=600 FM_DIAGNOSTICS=0 \
    FM_WATCH_HANDLING_SUCCESSOR=1 FM_UNBRIEFED_GRACE_SECS=0 bash "$dir/bin/fm-watch.sh" > "$dir/watch.out" 2>&1 &
  # shellcheck disable=SC2031 # $! belongs to the watcher launched above in this shell.
  child=$!
  for ((i=0; i<900; i++)); do
    [ -s "$dir/completion-started" ] && break
    kill -0 "$child" 2>/dev/null || break
    sleep 0.1
  done
  [ -s "$dir/completion-started" ] || fail "fixture did not reach native teardown: $(cat "$dir/watch.out")"
  [ ! -e "$dir/attempts" ] || fail 'fixture admitted the saved retry before completing its setup'
  # Open admission only after teardown starts, so reordering one poll is insufficient.
  : > "$dir/admit"
  for ((i=0; i<650; i++)); do
    if [ -e "$dir/replayed" ] && grep -Fq $'\tready-work:primary:dispatch\t' "$state/.wake-queue"; then break; fi
    sleep 0.1
  done
  if [ "$i" -ge 650 ] || [ -e "$dir/completion-ended" ]; then
    : > "$dir/release"
    wait_for_exit "$child" 100 || true
    fail "admission and ready work did not progress while teardown was held: $(cat "$dir/watch.out")"
  fi
  : > "$dir/release"
  wait_for_exit "$child" 600 || fail "watcher did not deliver ready work: $(cat "$dir/watch.out")"
  for ((i=0; i<600; i++)); do
    [ -e "$dir/completion-ended" ] && break
    sleep 0.1
  done
  [ -e "$dir/completion-ended" ] || fail 'fixture teardown could not finish after release'
  [ "$(cat "$dir/attempts")" = good ] || fail 'saved work was reordered or replayed twice'
  [ "$(wc -l < "$dir/completion-started")" -eq 1 ] || fail 'teardown was started twice'
  for id in good later; do
    cmp -s "$dir/$id.before" "$state/$id.spawn-deferred" || fail "saved argv for $id changed"
    [ ! -f "$state/$id.meta" ] || fail "$id launched past the deferred verdict"
  done
  sed -n '1,2p' "$state/.wake-queue" | cmp -s "$dir/queue-before" - || fail 'existing rows changed or moved'
  [ "$(awk -F '\t' 'NR>2 {print $2, $3, $4}' "$state/.wake-queue")" = '18723 check ready-work:primary:dispatch' ] ||
    fail "ready work was duplicated or announced by the wrong producer: $(cat "$state/.wake-queue")"
  cmp -s "$dir/owner-before" "$state/.branch-eligible-owner" || fail 'branch owner changed'
  cmp -s "$dir/grant-before" "$state/.branch-eligible-rows" || fail '18722 grant changed'
  cmp -s "$dir/pause-before" "$state/.pause-general" || fail 'pause changed'
  pass 'admission and one primary ready-work row advance while teardown is slow, preserving row 18722 and the original replay'
)

test_diagnostic_scope_mapping() {
  local dir="$TMP_ROOT/scope" home="$TMP_ROOT/scope/home" fakebin out rc
  mkdir -p "$dir/target"
  fm_test_spawn_home "$home" codex
  fakebin=$(fm_test_make_spawn_fakebin "$dir/fake")
  cat > "$home/config/crew-dispatch.json" <<'JSON'
{"diagnosis_scope":{"bounded":"routine","long":"complex","ambiguous":"complex"},"rules":[{"category":"routine","use":{"harness":"codex","model":"balanced"}},{"category":"complex","use":{"harness":"codex","model":"strong"}}]}
JSON
  FM_HOME="$home" bash "$ROOT/bin/fm-brief.sh" wrong --host --path "$dir/target" --category routine --dispatch-effort high >/dev/null || fail 'cannot scaffold unassessed task'
  python3 - "$home/data/wrong/brief.md" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1])
p.write_text(p.read_text().replace('{TASK}', 'Investigate ambiguous queue behavior.').replace('{FIRSTMATE_SPEC}', 'Find the cause.').replace('{CAPTAIN_REQUIREMENTS}', '1. Find the cause.'))
PY
  rc=0
  out=$(FM_DIAGNOSTICS=0 FM_FAKE_LAUNCH_LOG="$dir/wrong.launch" fm_test_run_spawn "$home" "$home/data/wrong/work" "$fakebin" wrong --host --harness codex --model balanced --effort high 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail 'task without an assessment launched'
  printf '\nDispatch diagnosis scope: ambiguous\n' >> "$home/data/wrong/brief.md"
  rc=0
  out=$(FM_DIAGNOSTICS=0 FM_FAKE_LAUNCH_LOG="$dir/wrong.launch" fm_test_run_spawn "$home" "$home/data/wrong/work" "$fakebin" wrong --host --harness codex --model balanced --effort high 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail 'ambiguous work launched with the routine category'
  assert_contains "$out" 'scope/category mismatch' 'refusal omitted the mismatch'
  [ ! -s "$dir/wrong.launch" ] || fail 'rejected worker reached the launcher'
  python3 - "$home/data/wrong/brief.md" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1]); p.write_text(p.read_text().replace('Dispatch category: routine', 'Dispatch category: complex'))
PY
  rc=0
  out=$(FM_DIAGNOSTICS=0 FM_FAKE_LAUNCH_LOG="$dir/right.launch" fm_test_run_spawn "$home" "$home/data/wrong/work" "$fakebin" wrong --host --harness codex --model strong --effort high 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "mapped complex dispatch failed: $out"
  grep -Fxq 'model=strong' "$home/state/wrong.meta" || fail 'mapped profile was not launched'
  pass 'configured diagnostic scopes reject a mismatched category before launch'
}

test_manual_profile_reaches_launch_and_record() {
  local dir="$TMP_ROOT/manual" home="$TMP_ROOT/manual/home" fakebin id category model effort reason out rc
  mkdir -p "$dir/target"
  fm_test_spawn_home "$home" codex
  fakebin=$(fm_test_make_spawn_fakebin "$dir/fake")
  cat > "$home/config/crew-dispatch.json" <<'J'
{"rules":[{"when":"simple","category":"simple","use":{"harness":"codex"}},
{"when":"complex","category":"complex","reason_required":true,"use":{"harness":"codex","model":"strong","effort":"high"}}]}
J
  for id in simple complex; do
    category=$id
    if [ "$id" = simple ]; then model=small; effort=low; reason='A bounded lookup'; else model=strong; effort=high; reason='Cross-cutting diagnosis'; fi
    FM_HOME="$home" bash "$ROOT/bin/fm-brief.sh" "$id" --host --path "$dir/target" --category "$category" --rationale "$reason" --dispatch-model "$model" --dispatch-effort "$effort" >/dev/null || fail "cannot prepare $id brief"
    python3 - "$home/data/$id/brief.md" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1])
p.write_text(p.read_text().replace('{TASK}', 'Check the task.').replace('{FIRSTMATE_SPEC}', 'Check the result.').replace('{CAPTAIN_REQUIREMENTS}', '1. Check the task.'))
PY
    rc=0
    out=$(FM_DIAGNOSTICS=0 FM_FAKE_LAUNCH_LOG="$dir/$id.launch" fm_test_run_spawn "$home" "$home/data/$id/work" "$fakebin" "$id" --host --harness codex) || rc=$?
    [ "$rc" -eq 0 ] || fail "$id dispatch failed: $out"
    assert_contains "$out" 'no diagnosis_scope mapping' 'legacy matrix did not warn'
    grep -Fxq "model=$model" "$home/state/$id.meta" || fail "$id model not recorded"
    grep -Fxq "effort=$effort" "$home/state/$id.meta" || fail "$id effort not recorded"
    grep -Fq "model_reasoning_effort=\"$effort\"" "$dir/$id.launch" || fail "$id effort missing from launch"
  done
  mv "$home/config/crew-dispatch.json" "$home/config/crew-dispatch.saved"
  FM_HOME="$home" bash "$ROOT/bin/fm-brief.sh" unprofiled --host --path "$dir/target" >/dev/null || fail 'cannot prepare unprofiled brief'
  python3 - "$home/data/unprofiled/brief.md" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1])
p.write_text(p.read_text().replace('{TASK}', 'Check the task.').replace('{FIRSTMATE_SPEC}', 'Check the result.').replace('{CAPTAIN_REQUIREMENTS}', '1. Check the task.'))
PY
  rc=0
  out=$(FM_DIAGNOSTICS=0 fm_test_run_spawn "$home" "$home/data/unprofiled/work" "$fakebin" unprofiled --host --harness codex) || rc=$?
  [ "$rc" -ne 0 ] || fail 'unprofiled launch used ambient defaults'
  assert_contains "$out" 'FM_MODEL_CATEGORY_OVERRIDE=1' 'refusal omitted the explicit skip'
  rc=0
  out=$(FM_MODEL_CATEGORY_OVERRIDE=1 FM_DIAGNOSTICS=0 fm_test_run_spawn "$home" "$home/data/unprofiled/work" "$fakebin" unprofiled --host --harness codex) || rc=$?
  [ "$rc" -eq 0 ] || fail "explicit legacy bypass failed: $out"
  grep -Fxq 'model=default' "$home/state/unprofiled.meta" || fail 'legacy model default was lost'
  grep -Fxq 'effort=default' "$home/state/unprofiled.meta" || fail 'legacy effort default was lost'
  FM_HOME="$home" bash "$ROOT/bin/fm-brief.sh" recorded --host --path "$dir/target" --dispatch-harness codex --dispatch-model small --dispatch-effort low --rationale 'Bounded lookup' >/dev/null || fail 'cannot prepare selected profile'
  python3 - "$home/data/recorded/brief.md" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1])
p.write_text(p.read_text().replace('{TASK}', 'Check the task.').replace('{FIRSTMATE_SPEC}', 'Check the result.').replace('{CAPTAIN_REQUIREMENTS}', '1. Check the task.'))
PY
  rc=0
  out=$(FM_DIAGNOSTICS=0 FM_FAKE_LAUNCH_LOG="$dir/recorded.launch" fm_test_run_spawn "$home" "$home/data/recorded/work" "$fakebin" recorded --host --harness codex) || rc=$?
  [ "$rc" -eq 0 ] || fail "brief-selected manual profile failed: $out"
  grep -Fxq 'model=small' "$home/state/recorded.meta" || fail 'brief-selected model not recorded'
  grep -Fxq 'effort=low' "$home/state/recorded.meta" || fail 'brief-selected effort not recorded'
  pass "manual simple and complex profiles reach launch and records"
}

# A transient allocation lock is watched without blocking the watcher or
# waiting for the next 30-second ready-work review.
test_watcher_retries_allocation_after_release() (
  local retry_dir=$TMP_ROOT/retry${FM_TEST_STOP_WATCHER:-0} home state lock child i released_at elapsed launched_at job_state
  mkdir -p "$retry_dir"; make_home "$retry_dir" only-good; home="$retry_dir/home"; state="$home/state"
  # shellcheck source=bin/fm-wake-lib.sh
  . "$ROOT/bin/fm-wake-lib.sh"
  lock="$retry_dir/allocation.lock"
  fm_lock_try_acquire "$lock" || fail 'fixture: acquire allocation lock'
  child=
  # The EXIT trap invokes this cleanup indirectly.
  # shellcheck disable=SC2329
  retry_fixture_cleanup() {
    local i job
    [ -z "$child" ] || { kill -TERM "$child" 2>/dev/null || true; wait_for_exit "$child" 100 || true; }
    fm_lock_release "$lock" || true
    for job in "$state"/good.jobs/autodispatch-*.json; do
      [ -f "$job" ] || continue
      for ((i=0; i<300; i++)); do
        case "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("state", ""))' "$job" 2>/dev/null)" in
          done|failed) break ;;
        esac
        sleep 0.1
      done
    done
  }
  trap retry_fixture_cleanup EXIT
  cat > "$retry_dir/bin/fm-spawn.sh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$1" >> "$retry_dir/attempts"
if [ -d "$lock" ]; then
  printf '%s\n' "$lock" > "$state/.autodispatch-lock-\$1"
  exit 76
fi
printf 'kind=ship\nlaunched_at=%s\n' "\$(date +%s)" > "$state/\$1.meta.tmp"
mv "$state/\$1.meta.tmp" "$state/\$1.meta"
SH
  chmod +x "$retry_dir/bin/fm-spawn.sh"
  fm_test_track_watcher_state "$state"
  date +%s > "$state/.cleanup-low-disk"; date +%s > "$state/.last-info-summary"
  env -u FM_WORKER_PROCESS_SCOPE PATH="$retry_dir/fakebin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_ROOT_OVERRIDE="$retry_dir" \
    FM_POLL=15 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=600 FM_DIAGNOSTICS=0 \
    bash "$retry_dir/bin/fm-watch.sh" > "$retry_dir/watch.out" 2>&1 &
  child=$!
  for ((i=0; i<600; i++)); do
    [ ! -f "$state/.autodispatch-lock-good" ] || break
    kill -0 "$child" 2>/dev/null || break
    sleep 0.1
  done
  [ -f "$state/.autodispatch-lock-good" ] || fail "watcher did not record contention: $(cat "$retry_dir/watch.out")"
  kill -0 "$child" 2>/dev/null || fail 'watcher stopped while allocation was held'
  [ ! -f "$state/.autodispatch-failed-good" ] || fail 'contention was recorded as a failure'
  if [ "${FM_TEST_STOP_WATCHER:-0}" = 1 ]; then
    for ((i=0; i<600; i++)); do
      job_state=$(python3 - "$state/good.jobs" <<'PYJOB'
import json, sys
from pathlib import Path
for path in Path(sys.argv[1]).glob('autodispatch-*.json'):
    print(json.loads(path.read_text()).get('state', ''))
PYJOB
)
      [ "$job_state" != running ] || break
      kill -0 "$child" 2>/dev/null || break
      sleep 0.1
    done
    [ "$job_state" = running ] || fail 'managed retry never started'
    kill -TERM "$child" 2>/dev/null || true
    wait_for_exit "$child" 100 || true
    child=
  fi
  released_at=$(date +%s)
  fm_lock_release "$lock" || fail 'fixture: release allocation lock'
  for ((i=0; i<1000; i++)); do
    [ ! -f "$state/good.meta" ] || break
    [ -z "$child" ] || kill -0 "$child" 2>/dev/null || break
    sleep 0.1
  done
  launched_at=$(sed -n 's/^launched_at=//p' "$state/good.meta" 2>/dev/null || true)
  elapsed=$(( ${launched_at:-released_at} - released_at ))
  if [ -n "$child" ]; then
    kill -TERM "$child" 2>/dev/null || true
    wait_for_exit "$child" 100 || true
    child=
  fi
  [ -n "$launched_at" ] || fail "watcher did not record a retry: $(cat "$retry_dir/watch.out")"
  [ "$elapsed" -lt 30 ] || fail "retry took ${elapsed}s, at least the 30-second review interval"
  [ "$(grep -c '^good$' "$retry_dir/attempts")" = 2 ] || fail 'watcher did not attempt exactly once after release'
  pass "managed retry launches on release (watcher stopped: ${FM_TEST_STOP_WATCHER:-0})"
)

# Repeated watcher scans share one live job; a later wait may use a new job
# after the previous one has finished.
test_retry_job_is_not_duplicated() {
  local dir=$TMP_ROOT/job home state count job
  mkdir -p "$dir"; make_home "$dir" only-good; home="$dir/home"; state="$home/state"
  python3 "$dir/bin/fm-task-job.py" --autodispatch "$state" good "$home" "$home/config" || fail 'cannot submit retry job'
  python3 "$dir/bin/fm-task-job.py" --autodispatch "$state" good "$home" "$home/config" || fail 'cannot revisit retry job'
  count=$(find "$state/good.jobs" -name 'autodispatch-*.json' | wc -l | tr -d ' ')
  [ "$count" = 1 ] || fail "live retry was duplicated ($count jobs)"
  for job in "$state"/good.jobs/autodispatch-*.json; do
    python3 - "$job" <<'PYJOB'
import json, sys
from pathlib import Path
p=Path(sys.argv[1]); record=json.loads(p.read_text()); record['state']='done'; p.write_text(json.dumps(record))
PYJOB
  done
  python3 "$dir/bin/fm-task-job.py" --autodispatch "$state" good "$home" "$home/config" || fail 'cannot submit a later retry'
  count=$(find "$state/good.jobs" -name 'autodispatch-*.json' | wc -l | tr -d ' ')
  [ "$count" = 2 ] || fail "later retry did not get a new job ($count jobs)"
  pass 'repeated scans share a live retry and later retries can start'
}

# A launch failure after the allocation wait is reported once and becomes a
# dispatch wait, retried on its schedule as the watcher's own launch failures
# are. A permanent failure held the task until the primary relaunched it by
# hand, even after a full worktree pool had room again.
test_retry_reports_real_failure() {
  local dir=$TMP_ROOT/retry-failure home state rc=0
  mkdir -p "$dir"; make_home "$dir" only-good; home="$dir/home"; state="$home/state"
  cat > "$dir/bin/fm-autodispatch.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' 'error: treehouse exhausted with protected work' >&2
printf '%s\n' 'warning: herdr presentation cleanup could not verify the exact pane' >&2
exit 1
SH
  chmod +x "$dir/bin/fm-autodispatch.sh"
  printf '%s\n' "$dir/allocation.lock" > "$state/.autodispatch-lock-good"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash "$dir/bin/fm-autodispatch-retry.sh" good "$home" "$state" "$home/config" >/dev/null || rc=$?
  [ "$rc" = 1 ] || fail "real failure returned $rc"
  [ ! -e "$state/.autodispatch-lock-good" ] || fail 'failed launch left a retry waiting'
  [ ! -e "$state/.autodispatch-failed-good" ] || fail 'a launch failure held the task for a manual relaunch'
  assert_contains "$(cut -f1-3 "$state/good.dispatch-wait")" $'internal\tprimary\tverified-recovery' 'the failure is not a scheduled retry'
  assert_contains "$(cat "$state/good.dispatch-wait")" 'error: treehouse exhausted with protected work' 'failure cause was lost'
  assert_contains "$(cat "$state/.wake-queue")" 'treehouse exhausted with protected work' 'failure did not reach the supervisor'
  pass 'a launch failure after the allocation wait is reported and retried on its schedule'
}

# A clean, available parked branch already landed locally but absent upstream
# explains why Treehouse refuses to recycle it. Dirty or unlanded work must not
# be mislabeled as that case.
test_treehouse_exhaustion_diagnosis() {
  local dir=$TMP_ROOT/treehouse-diagnosis repo slot out
  repo="$dir/project"; slot="$dir/slot"
  mkdir -p "$dir/fakebin" "$repo"
  fm_git_identity
  git -C "$repo" init -q -b main
  git -C "$repo" commit -qm base --allow-empty
  git -C "$repo" update-ref refs/remotes/origin/main HEAD
  git -C "$repo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  printf 'landed\n' > "$repo/landed"
  git -C "$repo" add landed
  git -C "$repo" commit -qm landed
  git -C "$repo" worktree add -qb fm/parked "$slot" main
  cat > "$dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' '[{"path":"$slot","status":"available","branch":"fm/parked"}]'
SH
  chmod +x "$dir/fakebin/treehouse"
  out=$(PATH="$dir/fakebin:$PATH" bash "$ROOT/bin/fm-treehouse-diagnose.sh" "$repo")
  assert_contains "$out" 'branch integrated into local main but absent from origin/main' 'missing local-only divergence diagnosis'
  printf 'uncommitted\n' >> "$slot/landed"
  out=$(PATH="$dir/fakebin:$PATH" bash "$ROOT/bin/fm-treehouse-diagnose.sh" "$repo")
  assert_contains "$out" 'uncommitted changes' 'dirty work was not reported'
  [[ "$out" != *'branch integrated into local main but absent from origin/main'* ]] || fail "dirty work was mislabeled: $out"
  git -C "$slot" checkout -q -- landed
  git -C "$slot" commit -qm unlanded --allow-empty
  out=$(PATH="$dir/fakebin:$PATH" bash "$ROOT/bin/fm-treehouse-diagnose.sh" "$repo")
  assert_contains "$out" 'branch absent from both local main and origin/main' 'unlanded work was mislabeled'
  pass "Treehouse exhaustion diagnosis distinguishes locally landed branches from dirty and unlanded work"
}

# After the allocation wait, a task the dispatcher leaves to the primary says why.
test_retry_names_why_it_is_not_launchable() {
  local dir=$TMP_ROOT/retry-skip home state rc=0
  mkdir -p "$dir"; make_home "$dir" only-good; home="$dir/home"; state="$home/state"
  cat > "$dir/bin/fm-autodispatch.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "not auto-launchable: dispatch category 'x' needs a recorded effort" >&2
exit 3
SH
  chmod +x "$dir/bin/fm-autodispatch.sh"
  printf '%s\n' "$dir/allocation.lock" > "$state/.autodispatch-lock-good"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash "$dir/bin/fm-autodispatch-retry.sh" good "$home" "$state" "$home/config" >/dev/null || rc=$?
  [ "$rc" = 1 ] || fail "skip after the wait returned $rc"
  assert_contains "$(cat "$state/.wake-queue")" "needs a recorded effort" 'the skip reason did not reach the primary'
  pass 'a task left to the primary after the allocation wait names its reason'
}

# A refusal the dispatcher recorded as a retryable wait keeps that wait.
test_retry_keeps_the_dispatchers_wait() {
  local dir=$TMP_ROOT/retry-wait home state rc=0
  mkdir -p "$dir"; make_home "$dir" only-good; home="$dir/home"; state="$home/state"
  cat > "$dir/bin/fm-autodispatch.sh" <<'SH'
#!/usr/bin/env bash
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
STATE=$FM_STATE_OVERRIDE
. "$SCRIPT_DIR/fm-wake-lib.sh"
. "$SCRIPT_DIR/fm-dispatch-wait-lib.sh"
fm_dispatch_wait_record good internal ready-work 'could not read ready work' || exit 1
printf '%s\n' 'not auto-launchable: could not read ready work' >&2
exit 3
SH
  chmod +x "$dir/bin/fm-autodispatch.sh"
  printf '%s\n' "$dir/allocation.lock" > "$state/.autodispatch-lock-good"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash "$dir/bin/fm-autodispatch-retry.sh" good "$home" "$state" "$home/config" >/dev/null || rc=$?
  [ "$rc" = 1 ] || fail "a recorded wait returned $rc"
  [ ! -e "$state/.autodispatch-failed-good" ] || fail 'a recorded retryable wait became a manual relaunch'
  assert_contains "$(cat "$state/good.dispatch-wait")" 'could not read ready work' 'the dispatcher wait was lost'
  pass "a refusal the dispatcher recorded as a wait keeps its retry"
}

# An older background retry also kept, as a permanent failure, a refusal the
# dispatcher had recorded as a retryable wait; that wait now governs it.
test_old_failure_marker_yields_to_its_wait() {
  local dir=$TMP_ROOT/old-marker home state spawned
  mkdir -p "$dir"; make_home "$dir" only-good; home="$dir/home"; state="$home/state"; spawned="$dir/spawn.log"
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" hold good --kind external --reason fixture >/dev/null || fail "fixture: hold good"
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" add waited 'Launch after a recorded wait' --repo demo --kind ship >/dev/null || fail "fixture: add waited"
  mkdir -p "$home/data/waited"
  printf '# Task\n## Captain'"'"'s intent\nx\n## Firstmate spec\ny\nDispatch category: standard\nDelivery contract: mode=local-only\nShip branch: fm/waited\n' > "$home/data/waited/brief.md"
  STATE=$state SCRIPT_DIR="$ROOT/bin" bash -c '. "$1/fm-wake-lib.sh"; . "$1/fm-dispatch-wait-lib.sh"
    fm_dispatch_wait_record waited internal ready-work "could not read ready work"' _ "$ROOT/bin" || fail 'fixture: record the wait'
  printf '%s\n' 'not auto-launchable after waiting for allocation: could not read ready work' > "$state/.autodispatch-failed-waited"
  fm_test_track_watcher_state "$state"
  date +%s > "$state/.cleanup-low-disk"; date +%s > "$state/.last-info-summary"
  run_watch_until "$dir" "$state" 'waited ' "$spawned" 300 FM_DISPATCH_INTERNAL_RETRY_SECONDS=0 ||
    fail "a recorded wait stayed behind an old failure marker: $(cat "$dir/watch-run.out")"
  pass "an old failure marker yields to the wait the dispatcher recorded"
}

# A failed automatic launch is an internal dispatch wait: the primary is told
# once with the launch error, and the watcher retries the launch on that wait's
# schedule while the task stays queued, and not once it is held.
test_failed_launch_retries_while_queued() {
  local dir=$TMP_ROOT/failed-reminder home state queue spawned
  mkdir -p "$dir"; make_home "$dir" only-good; home="$dir/home"; state="$home/state"; queue="$state/.wake-queue"
  spawned="$dir/spawn.log"
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" hold good --kind external --reason fixture >/dev/null || fail "fixture: hold good"
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" add fail-one 'Launch that fails' --repo demo --kind ship >/dev/null || fail "fixture: add fail-one"
  mkdir -p "$home/data/fail-one"
  printf '# Task\n## Captain'"'"'s intent\nx\n## Firstmate spec\ny\nDispatch category: standard\nDelivery contract: mode=local-only\nShip branch: fm/fail-one\n' > "$home/data/fail-one/brief.md"
  fm_test_track_watcher_state "$state"
  date +%s > "$state/.cleanup-low-disk"; date +%s > "$state/.last-info-summary"
  run_watch_until "$dir" "$state" 'primary-action:fail-one:dispatch-internal' "$queue" 300 ||
    fail "no failure wake: $(cat "$dir/watch-run.out")"
  grep -F 'primary-action:fail-one:dispatch-internal' "$queue" | grep -qF 'error: boom' || fail "the notice lost the launch error: $(cat "$queue")"
  [ ! -e "$state/.autodispatch-failed-fail-one" ] || fail 'a failed launch waited for a manual relaunch'
  # The primary has read that wake, so each later watcher starts from an empty queue.
  : > "$queue"; : > "$spawned"
  run_watch_until "$dir" "$state" 'fail-one ' "$spawned" 300 FM_DISPATCH_INTERNAL_RETRY_SECONDS=0 ||
    fail "a failed launch was not retried while the task stayed queued: $(cat "$dir/watch-run.out")"
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" hold fail-one --kind external --reason fixture >/dev/null || fail "fixture: hold fail-one"
  : > "$queue"; : > "$spawned"
  run_watch_until "$dir" "$state" 'never-appears' "$queue" 20 FM_DISPATCH_INTERNAL_RETRY_SECONDS=0 || true
  ! grep -qF 'fail-one ' "$spawned" || fail "a held task was relaunched: $(cat "$spawned")"
  pass "a failed automatic launch is retried on its dispatch-wait schedule while queued and not once held"
}

# A higher-priority task waiting for home capacity keeps its place: a task behind
# it must not launch into the lane it waits for, even when that task would fit.
test_deferred_task_keeps_its_place() {
  local dir=$TMP_ROOT/priority home state holder
  mkdir -p "$dir"; make_home "$dir" only-good; home="$dir/home"; state="$home/state"
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" add urgent 'Urgent work' --repo demo --kind ship --priority 0 >/dev/null || fail "fixture: add urgent"
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" add nobrief 'Ship nobody briefed' --repo demo --kind ship --priority 3 >/dev/null || fail "fixture: add nobrief"
  FM_HOME="$home" bash "$ROOT/bin/fm-tasks-axi.sh" update good --priority 2 >/dev/null || fail "fixture: prioritize good"
  mkdir -p "$home/data/urgent"
  sed 's#fm/good#fm/urgent#' "$home/data/good/brief.md" > "$home/data/urgent/brief.md"
  printf '%s\n' "$dir/proj" > "$state/urgent.spawn-deferred"
  printf '%s\n' 'memory: no room for a 0.46 GB lane' > "$state/urgent.spawn-deferred.reason"
  # Another replay is still running, so the waiting task cannot start this cycle.
  sleep 600 &
  # shellcheck disable=SC2031
  holder=$!
  printf '%s\n' "$holder" > "$state/.spawn-retry.pid"
  fm_test_track_watcher_state "$state"
  date +%s > "$state/.cleanup-low-disk"; date +%s > "$state/.last-info-summary"
  # The unbriefed row sits behind both tasks, so its notice proves the pass reached the end of the queue.
  if ! run_watch_until "$dir" "$state" 'nobrief: no brief yet' "$state/.wake-queue" 300 FM_UNBRIEFED_GRACE_SECS=0; then
    kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null || true
    fail "the watcher never finished its dispatch pass: $(cat "$dir/watch-run.out")"
  fi
  kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null || true
  ! grep -q '^good ' "$dir/spawn.log" 2>/dev/null || fail "a lower-priority task launched ahead of the one waiting for capacity"
  [ -f "$state/urgent.spawn-deferred" ] || fail "the waiting task lost its place"
  pass "a task waiting for capacity keeps its place against lower-priority launches"
}

if [ "${FM_AUTODISPATCH_TEST_LIVE_RESULT:-0}" = 1 ]; then
  test_watcher_continues_without_lanes
  exit $?
fi

if [ "${FM_TEST_CAPACITY_GAPS_ONLY:-0}" = 1 ]; then
  test_retry_names_why_it_is_not_launchable
  test_failed_launch_retries_while_queued
  test_deferred_task_keeps_its_place
  exit 0
fi

if [ "${FM_TEST_DEFERRED_LOCK_ONLY:-0}" = 1 ]; then
  test_deferred_spawn_survives_lock_contention
  exit 0
fi

if [ "${FM_TEST_SAVED_RETRY_ONLY:-0}" = 1 ]; then
  test_saved_dispatch_uses_live_admission
  test_deferred_spawn_keeps_the_beacon_alive
  exit 0
fi

if [ "${FM_TEST_INSTALLATION_RETRY_ONLY:-0}" = 1 ]; then
  test_saved_dispatch_uses_live_admission installation
  exit $?
fi

if [ "${FM_TEST_STALE_DEFERRAL_ONLY:-0}" = 1 ]; then
  test_deferral_of_a_task_no_longer_queued_is_dropped
  test_unreplayable_deferral_is_dropped
  test_ready_work_stall_pages_a_firstmate_fault
  test_failing_ready_view_pages_a_firstmate_fault
  exit 0
fi

if [ "${FM_TEST_SLOW_COMPLETION_ONLY:-0}" = 1 ]; then
  test_slow_completion_allows_ready_work
  exit 0
fi

if [ "${FM_TEST_AUTODISPATCH_RETRY_ONLY:-0}" = 1 ]; then
  test_watcher_retries_allocation_after_release || exit $?
  exit 0
fi

if [ "${FM_TEST_TREEHOUSE_DIAGNOSIS_ONLY:-0}" = 1 ]; then
  test_treehouse_exhaustion_diagnosis
  exit 0
fi

if [ "${FM_TEST_SNAPSHOT_RACE_ONLY:-0}" = 1 ]; then
  test_snapshot_races_native_dispatch
  exit 0
fi

if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
  exit $?
fi

if [ "${FM_TEST_MATRIX_ONLY:-0}" = 1 ]; then
  test_autodispatch_resolves_the_spawn
  test_ready_dispatch_routes_by_type
  test_scaffolded_ship_launches_itself
  test_diagnostic_scope_mapping
  test_manual_profile_reaches_launch_and_record
  exit 0
fi
test_autodispatch_resolves_the_spawn
test_missing_inputs_are_reported_together
test_ordered_profiles_take_the_first_with_quota
test_ready_dispatch_routes_by_type
test_scaffolded_ship_launches_itself
test_diagnostic_scope_mapping
test_manual_profile_reaches_launch_and_record
test_treehouse_exhaustion_diagnosis
test_retry_job_is_not_duplicated
test_retry_reports_real_failure
test_retry_names_why_it_is_not_launchable
test_retry_keeps_the_dispatchers_wait
test_watcher_retries_allocation_after_release || exit $?
FM_TEST_STOP_WATCHER=1 test_watcher_retries_allocation_after_release || exit $?
test_snapshot_races_native_dispatch
test_watcher_launches_ready_work
test_watcher_reselects_when_the_first_task_resumes
test_work_queued_during_the_pause_reaches_the_primary_once
test_unbriefed_queued_ship_reaches_the_primary
test_deferral_of_a_task_no_longer_queued_is_dropped
test_unreplayable_deferral_is_dropped
test_capacity_denial_pages_a_firstmate_fault
test_ready_work_stall_pages_a_firstmate_fault
test_failing_ready_view_pages_a_firstmate_fault
test_general_pause_stops_automatic_dispatch
test_failed_launch_retries_while_queued
test_old_failure_marker_yields_to_its_wait
test_deferred_task_keeps_its_place
test_watcher_classifies_cpu_deferral
test_deferred_spawn_keeps_the_beacon_alive
test_deferred_spawn_survives_lock_contention
test_failing_deferred_replays_page_the_held_line
test_saved_dispatch_uses_live_admission
test_saved_dispatch_uses_live_admission installation
test_slow_completion_allows_ready_work
test_watcher_continues_without_lanes
