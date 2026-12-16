#!/usr/bin/env bash
# Check the shared receipt independently of either primary adapter.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
home=$(fm_test_tmproot fm-dispatch-wait)
export FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DIAGNOSTICS=0
STATE=$FM_STATE_OVERRIDE
SCRIPT_DIR="$ROOT/bin"
mkdir -p "$STATE" "$home/data" "$home/config"
# shellcheck source=/dev/null # Production libraries are canonical lint roots.
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=/dev/null # Production library is a canonical lint root.
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=/dev/null # Production library is a canonical lint root.
. "$SCRIPT_DIR/fm-dispatch-wait-lib.sh"

marker="$STATE/example.spawn-deferred"
printf '%s\n%s\0%s\0' "$home" example --scout > "$marker"
cp "$marker" "$home/original"
fm_dispatch_wait_record example capacity home-load 'Reserved limit reached.'
fm_dispatch_wait_read example
assert_equals capacity "$FM_DISPATCH_WAIT_KIND" 'capacity classification'
assert_equals admitted-under-reservation "$FM_DISPATCH_WAIT_TRIGGER" 'capacity trigger'
fm_dispatch_wait_may_retry example || fail 'capacity cannot be rechecked by its owner'

fm_dispatch_wait_record example capacity herdr-presentation 'Herdr presentation lock busy'
fm_dispatch_wait_read example
assert_equals herdr-presentation-available "$FM_DISPATCH_WAIT_TRIGGER" 'a busy session lost its retry condition'
cmp "$marker" "$home/original" || fail 'presentation contention rewrote the saved request'
fm_dispatch_wait_may_retry example || fail 'the live owner cannot recheck a saved presentation'

fm_dispatch_wait_record example capacity codex-weekly-quota 'Codex weekly quota is at or below 6% remaining'
fm_dispatch_wait_read example
assert_equals codex-weekly-quota "$FM_DISPATCH_WAIT_TRIGGER" 'the weekly quota hold has a scheduled recheck'
if fm_dispatch_wait_may_retry example; then fail 'a fresh quota hold was immediately retried'; fi
touch -t 200001010000 "$STATE/example.dispatch-wait"
fm_dispatch_wait_may_retry example || fail 'an aged quota hold must allow another native admission check'

fm_dispatch_wait_record example dependency blocked-row 'A backlog prerequisite remains open.'
fm_dispatch_wait_read example
assert_equals dependency-producer "$FM_DISPATCH_WAIT_OWNER" 'dependency owner'
assert_equals canonical-eligibility-restored "$FM_DISPATCH_WAIT_TRIGGER" 'dependency trigger'
fm_dispatch_wait_may_retry example || fail 'a canonically eligible task cannot retry after its prerequisite clears'

fm_dispatch_wait_record example permission profile 'The configured profile rejected the request.'
fm_dispatch_wait_read example
key=$(fm_dispatch_wait_key)
fm_dispatch_wait_publish example >/dev/null || fail 'permission notice unavailable'
fm_dispatch_wait_publish example >/dev/null || fail 'permission notice could not be reconciled'
[ "$(grep -Fc "primary-action:example:$key" "$STATE/.wake-queue")" = 1 ] || fail 'permission notice repeated'
# The watcher republishes each wait every poll: an identical published check
# returns without the wake queue's lock, which every drain and notice needs.
fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" || fail 'hold the wake queue lock'
fm_dispatch_wait_publish example >/dev/null &
publisher=$!
waited=0
while kill -0 "$publisher" 2>/dev/null && [ "$waited" -lt 50 ]; do sleep 0.1; waited=$((waited + 1)); done
if kill -0 "$publisher" 2>/dev/null; then
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  wait "$publisher" || :
  fail 'an identical republication waited for the wake queue lock'
fi
wait "$publisher" || fail 'an identical republication failed'
fm_lock_release "$FM_WAKE_QUEUE_LOCK"
printf 'resolved [key=unrelated]: An unrelated choice\n' > "$STATE/example.status"
if fm_dispatch_wait_may_retry example; then fail 'an unrelated resolution reopened a rejected launch'; fi
printf 'resolved [key=%s]: The operator corrected the approved profile\n' "$key" >> "$STATE/example.status"
fm_dispatch_wait_may_retry example || fail 'the applicable resolution did not reopen native verification'
fm_dispatch_wait_record example permission profile 'The configured profile rejected the request.'
if fm_dispatch_wait_may_retry example; then fail 'an old resolution authorized another refused attempt'; fi

fm_dispatch_wait_record example internal capacity-reader 'Reserved admission could not be read.'
[ ! -e "$STATE/primary-actions/example/$key" ] || fail 'a changed cause left the old decision open'
fm_dispatch_wait_read example
assert_equals internal "$FM_DISPATCH_WAIT_KIND" 'internal read failure classification'
assert_equals capacity-read-under-reservation "$FM_DISPATCH_WAIT_TRIGGER" 'internal read recovery trigger'
fm_dispatch_wait_may_retry example || fail 'the capacity owner cannot verify recovery under reservation'
fm_dispatch_wait_record example permission profile 'The configured profile rejected the request.'
fm_dispatch_wait_read example
next_key=$(fm_dispatch_wait_key)
[ "$next_key" != "$key" ] || fail 'a recurring rejection reused the closed occurrence'
fm_dispatch_wait_publish example >/dev/null || fail 'the recurrent rejection lost its notice'
fm_dispatch_wait_publish example >/dev/null || fail 'the recurrent rejection could not be reconciled'
[ -f "$STATE/primary-actions/example/$next_key" ] || fail 'the recurrent rejection has no open action'
[ "$(grep -Fc "primary-action:example:$next_key" "$STATE/.wake-queue")" = 1 ] || fail 'the recurrent notice repeated'
printf 'resolved [key=%s]: Old occurrence\n' "$key" >> "$STATE/example.status"
if fm_dispatch_wait_may_retry example; then fail 'the old key reopened the recurring rejection'; fi
printf 'resolved [key=%s]: Current occurrence resolved\n' "$next_key" >> "$STATE/example.status"
fm_dispatch_wait_may_retry example || fail 'the current occurrence cannot recheck its request'
bash "$SCRIPT_DIR/fm-primary-action.sh" resolve example "$next_key" || fail 'the action could not be closed'
fm_dispatch_wait_record example permission profile 'The configured profile rejected the request.'
fm_dispatch_wait_read example
rejected_again=$(fm_dispatch_wait_key)
[ "$rejected_again" != "$next_key" ] || fail 'a rejection after resolution reused the closed occurrence'
if fm_dispatch_wait_may_retry example; then fail 'the resolved occurrence applied to the renewed refusal'; fi
fm_dispatch_wait_publish example >/dev/null || fail 'the renewed rejection lost its notice'
fm_dispatch_wait_publish example >/dev/null || fail 'the renewed rejection could not be reconciled'
[ -f "$STATE/primary-actions/example/$rejected_again" ] || fail 'the renewed refusal has no open action'
[ "$(grep -Fc "primary-action:example:$rejected_again" "$STATE/.wake-queue")" = 1 ] || fail 'the renewed notice repeated'

# The dispatcher reads readiness before the brief, so the row must be ready.
printf 'backend = "markdown"\n[markdown]\npath = "data/backlog.md"\n' > "$home/.tasks.toml"
printf '## In flight\n\n## Queued\n\n- [ ] brief-needed - Work (kind: ship)\n\n## Done\n' > "$home/data/backlog.md"
rc=0
bash "$SCRIPT_DIR/fm-autodispatch.sh" brief-needed >/dev/null 2>&1 || rc=$?
[ "$rc" = 3 ] || fail 'an incomplete brief changed the ordinary dispatcher outcome'
fm_dispatch_wait_read brief-needed || fail 'the dispatcher did not record the missing brief'
assert_equals dependency "$FM_DISPATCH_WAIT_KIND" 'an incomplete brief is an input dependency'
assert_equals dispatch-input-completed "$FM_DISPATCH_WAIT_TRIGGER" 'an incomplete brief needs input'
missing_brief=$(fm_dispatch_wait_key)
fm_dispatch_wait_publish brief-needed >/dev/null || fail 'missing-brief notice unavailable'
mkdir "$home/data/brief-needed"
printf '# Draft only\n' > "$home/data/brief-needed/brief.md"
rc=0
bash "$SCRIPT_DIR/fm-autodispatch.sh" brief-needed >/dev/null 2>&1 || rc=$?
[ "$rc" = 3 ] || fail 'an unfinished brief changed the ordinary dispatch outcome'
fm_dispatch_wait_read brief-needed || fail 'the dispatcher lost the new input evidence'
unfinished_brief=$(fm_dispatch_wait_key)
[ "$missing_brief" != "$unfinished_brief" ] || fail 'different missing input reused the old notice'
fm_dispatch_wait_publish brief-needed >/dev/null || fail 'updated input notice unavailable'
[ ! -e "$STATE/primary-actions/brief-needed/$missing_brief" ] || fail 'the old input notice stayed open'
grep -Fq 'finish its task sections' "$STATE/primary-actions/brief-needed/$unfinished_brief" ||
  fail 'the open action does not describe the current missing input'
[ "$(grep -Fc "primary-action:brief-needed:$unfinished_brief" "$STATE/.wake-queue")" = 1 ] ||
  fail 'the new input notice was not recorded exactly once'
printf 'backend = "markdown"\n[markdown]\npath = "data/backlog.md"\n' > "$home/.tasks.toml"
printf '## In flight\n\n## Queued\n\n- [ ] project-needed - Work (repo: absent) (kind: ship)\n\n## Done\n' > "$home/data/backlog.md"
mkdir "$home/data/project-needed"
cat > "$home/data/project-needed/brief.md" <<'BRIEF'
# Task
## Captain's intent
Review a local document.

## Firstmate spec
Preserve the result.

Delivery contract: mode=local-only
BRIEF
rc=0
bash "$SCRIPT_DIR/fm-autodispatch.sh" project-needed >/dev/null 2>&1 || rc=$?
[ "$rc" = 3 ] || fail 'an incomplete project changed the ordinary dispatcher outcome'
fm_dispatch_wait_read project-needed || fail 'the dispatcher did not record the missing project'
assert_equals dependency "$FM_DISPATCH_WAIT_KIND" 'an incomplete project is an input dependency'
# The brief also lacks its profile, so the reason names every missing input.
assert_contains "$FM_DISPATCH_WAIT_REASON" 'a project directory for absent' 'the cause should identify the missing directory'
cmp -s "$marker" "$home/original" || fail 'a refusal altered the saved invocation'

# A failed launch is retried by code once its wait is old enough; the same
# failure keeps its notified version and restarts the interval.
fm_dispatch_wait_record failing internal spawn-1 'The launch failed with exit 1. error: worktree is busy'
fm_dispatch_wait_read failing
failing_key=$(fm_dispatch_wait_key)
if fm_dispatch_wait_may_retry failing; then fail 'a fresh launch failure retried at once'; fi
touch -t 202001010000 "$STATE/failing.dispatch-wait"
fm_dispatch_wait_may_retry failing || fail 'an old launch failure waited for its owner forever'
FM_DISPATCH_INTERNAL_RETRY_SECONDS=0 fm_dispatch_wait_may_retry failing || fail 'a zero interval did not retry'
fm_dispatch_wait_record failing internal spawn-1 'The launch failed with exit 1. error: worktree is busy'
fm_dispatch_wait_read failing
assert_equals "$failing_key" "$(fm_dispatch_wait_key)" 'the same launch failure renewed its notice'
if fm_dispatch_wait_may_retry failing; then fail 'a repeated failure retried before its interval'; fi
# A refusal the dispatcher derives from configured profiles is re-evaluated
# after an interval instead of waiting for a primary resolution.
fm_dispatch_wait_record profiled permission dispatch-profile "dispatch category 'critical' has no approved profile"
fm_dispatch_wait_read profiled
profiled_key=$(fm_dispatch_wait_key)
assert_equals primary "$FM_DISPATCH_WAIT_OWNER" 'a profile refusal left its notice owner'
assert_equals dispatch-profile-configured "$FM_DISPATCH_WAIT_TRIGGER" 'a profile refusal has no configured recheck'
if fm_dispatch_wait_may_retry profiled; then fail 'a fresh profile refusal retried at once'; fi
touch -t 202001010000 "$STATE/profiled.dispatch-wait"
fm_dispatch_wait_may_retry profiled || fail 'a profile refusal waited for a primary resolution forever'
fm_dispatch_wait_record profiled permission dispatch-profile "dispatch category 'critical' has no approved profile"
fm_dispatch_wait_read profiled
assert_equals "$profiled_key" "$(fm_dispatch_wait_key)" 'the same profile refusal renewed its notice'
line=$(fm_dispatch_wait_failure_line $'spawning\nerror: worktree is busy\n\n')
assert_equals ' error: worktree is busy' "$line" 'the launch failure kept its last line'
line=$(fm_dispatch_wait_failure_line $'error: no slot\ncleanup: closed endpoint x\n')
assert_equals ' error: no slot' "$line" 'the cleanup line hid the launch error'
pass 'dispatch waits preserve the invocation, require applicable evidence and notify once'
