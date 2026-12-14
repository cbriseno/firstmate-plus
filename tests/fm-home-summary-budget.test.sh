#!/usr/bin/env bash
# An ordinary budget tick must see a registered ledger without a preceding view.
set -u
# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-home-summary-budget)
parent="$TMP_ROOT/parent"
child="$TMP_ROOT/child"
trap fm_test_cleanup EXIT
mkdir -p "$parent"/{state,config,data,projects} "$child"/{state,config,data,projects,bin} \
  "$TMP_ROOT/diag/firstmate" "$TMP_ROOT/slots"
printf '# Fixture\n' > "$child/AGENTS.md"
printf 'mate\n' > "$child/.fm-secondmate-home"
printf '## In flight\n\n## Queued\n\n## Done\n' > "$child/data/backlog.md"
printf -- '- mate - fixture domain (home: %s; scope: fixture; projects: firstmate; added 2026-08-28)\n' "$child" > "$parent/data/secondmates.md"
unset FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE FM_BUDGETS
export FM_DIAGNOSTICS_HOME="$TMP_ROOT/diag" FM_TEST_LOCK_DIR="$TMP_ROOT/slots"
FM_HOME="$child" "$ROOT/bin/fm-home-summary-refresh.sh" || fail 'initial publication failed'
generated=$(jq -r '.generated_epoch' "$child/state/home-summary.json")
printf '{"age_seconds":64,"observed_epoch":1}\n' > "$parent/state/.home-summary-read.json"
FM_HOME="$parent" FM_SNAPSHOT_NOW_EPOCH="$((generated + 900))" python3 "$ROOT/bin/fm-budgets.py" check >/dev/null ||
  fail 'ordinary budget check failed'
jq -e '.measures.home_summary_age_s | .value == 900 and .exceeded == false' "$parent/state/budgets.json" >/dev/null ||
  fail 'ordinary budget tick did not observe the registered ledger at 900 seconds'
pass 'the ordinary budget tick reads the registered ledger at the boundary'
check_summary() {
  FM_HOME="$parent" FM_SNAPSHOT_NOW_EPOCH="$1" FM_SSH_BIN="$TMP_ROOT/ssh" \
    python3 "$ROOT/bin/fm-budgets.py" check >/dev/null || fail 'ordinary budget check failed'
}
measure() {
  jq -e ".measures.home_summary_age_s | $1" "$parent/state/budgets.json" >/dev/null ||
    fail "unexpected measure: $(jq -c '.measures.home_summary_age_s' "$parent/state/budgets.json")"
}

# A local reader delivers the old publication while its owner is unavailable.
prior=$(cat "$child/state/home-summary.json")
mv "$child/state/home-summary.json" "$child/state/prior.json"
check_summary "$((generated + 901))"
measure '.value == 901 and .exceeded and .observation.routes[0].source == "local-ledger-cache"
  and .observation.routes[0].outcome == "missing-ledger"'
grep -Fq 'mate via local-ledger-cache (missing-ledger)' "$parent/state/budget-home_summary_age_s.budget-alarm" ||
  fail 'wake does not identify the selected local copy'
[ ! -e "$child/state/home-summary.json" ] || fail 'parent ran the local publisher'
mv "$child/state/prior.json" "$child/state/home-summary.json"
[ "$(cat "$child/state/home-summary.json")" = "$prior" ] || fail 'old local ledger changed'
pass 'a missing live local ledger preserves the last-known age and names its source'

# Keep the real local transport framing and the confined remote read. The fake
# SSH executable models only reachability and records every command sent.
cat > "$TMP_ROOT/ssh" <<'SH'
#!/usr/bin/env bash
set -eu
while [ "$1" != -- ]; do shift; done
shift
host=$1
shift 4
home=$(perl -MMIME::Base64=decode_base64 -e 'print decode_base64($ARGV[0])' "$1")
args=()
while IFS= read -r -d '' arg; do args+=("$arg"); done \
  < <(perl -MMIME::Base64=decode_base64 -e 'print decode_base64($ARGV[0])' "$2")
printf '%s\t%s\n' "$host" "${args[0]}" >> "$FM_SUMMARY_TEST_TRANSPORT"
case "$(cat "$FM_SUMMARY_TEST_MODE")" in
  offline) exit 255 ;;
  partial)
    cat "$home/state/home-summary.json"
    exit 255 ;;
  legacy)
    [ "${#args[@]}" -le 4 ] || exit 2 ;;
esac
FM_HOME="$home" bash "$FM_SUMMARY_TEST_ROOT/bin/${args[0]}" "${args[@]:1}"
SH
chmod +x "$TMP_ROOT/ssh"
export FM_SUMMARY_TEST_TRANSPORT="$TMP_ROOT/transport" FM_SUMMARY_TEST_MODE="$TMP_ROOT/mode" FM_SUMMARY_TEST_ROOT="$ROOT"
printf 'online\n' > "$FM_SUMMARY_TEST_MODE"
printf -- '- mate - fixture domain (host: fixture; root: %s; home: %s; scope: fixture; projects: firstmate; added 2026-08-28)\n' \
  "$ROOT" "$child" > "$parent/data/secondmates.md"
# A route change between the snapshot and the SSH wrapper must not read
# another home and attribute its publication to the sampled route.
if FM_HOME="$parent" FM_SSH_BIN="$TMP_ROOT/ssh" "$ROOT/bin/fm-on.sh" \
    --expect-route old-fixture "$ROOT" "$child" mate fm-remote-file.sh get state/home-summary.json 2>/dev/null; then
  fail 'transport accepted a route other than the sampled registration'
fi
[ ! -e "$FM_SUMMARY_TEST_TRANSPORT" ] || fail 'route mismatch reached SSH'
# Start the remote alarm episode independently of the preceding local case.
rm -f -- "$parent/state/.budgets-cache.json" "$parent/state/budget-home_summary_age_s.budget-alarm"
check_summary "$((generated + 900))"
measure '.value == 900 and .exceeded == false and .observation.complete
  and .observation.routes[0].source == "remote-ledger"'
printf 'offline\n' > "$FM_SUMMARY_TEST_MODE"
check_summary "$((generated + 901))"
measure '.value == 901 and .exceeded and (.observation.complete | not) and
  (.observation.routes[0] | .id == "mate" and .host == "fixture" and .outcome == "unreachable"
   and .source == "remote-ledger-cache" and .read_epoch - .generated_epoch == 901)'
grep -Fq 'mate via remote-ledger-cache (unreachable) on fixture' "$parent/state/budget-home_summary_age_s.budget-alarm" ||
  fail 'wake does not identify the selected remote copy'
rm -f -- "$parent/state/budget-home_summary_age_s.budget-alarm"
printf 'partial\n' > "$FM_SUMMARY_TEST_MODE"
check_summary "$((generated + 902))"
measure '.value == 902 and .exceeded and .observation.routes[0].source == "remote-ledger-cache"'
[ ! -e "$parent/state/budget-home_summary_age_s.budget-alarm" ] || fail 'repeat tick emitted a duplicate alarm'
[ "$(sort -u "$FM_SUMMARY_TEST_TRANSPORT")" = "$(printf 'fixture\tfm-remote-file.sh')" ] ||
  fail 'parent launched another command over the remote route'
[ "$(wc -l < "$FM_SUMMARY_TEST_TRANSPORT")" -eq 3 ] || fail 'ordinary ticks did not use exactly one transfer each'
pass 'remote ticks preserve a cached 901-second breach and throttle repeated alarms'

# An older owner still accepts the original bounded get during an upgrade.
printf 'legacy\n' > "$FM_SUMMARY_TEST_MODE"
check_summary "$((generated + 900))"
measure '.value == 900 and .exceeded == false and .observation.complete
  and .observation.routes[0].source == "remote-ledger"'
[ "$(wc -l < "$FM_SUMMARY_TEST_TRANSPORT")" -eq 5 ] || fail 'legacy get did not use one compatibility retry'
pass 'an updated parent reads a live ledger from an older owner'

# The next ordinary tick picks up a new owner publication without a view.
FM_HOME="$child" "$ROOT/bin/fm-home-summary-refresh.sh" || fail 'owner could not publish'
printf 'online\n' > "$FM_SUMMARY_TEST_MODE"
recovered=$(jq -r '.generated_epoch' "$child/state/home-summary.json")
[ "$recovered" -gt "$generated" ] || fail 'fixture did not produce a new generation'
check_summary "$recovered"
measure '.value == 0 and .exceeded == false and .observation.routes[0].source == "remote-ledger"'
printf -- '- missing - fixture domain (home: %s; scope: fixture; projects: firstmate; added 2026-08-28)\n' \
  "$TMP_ROOT/missing" >> "$parent/data/secondmates.md"
check_summary "$recovered"
measure '.value == null and .exceeded == null and (.observation.complete | not)
  and any(.observation.routes[]; .id == "missing" and .source == null and .outcome == "invalid-route")'
check_summary "$((recovered + 901))"
measure '.value == 901 and .exceeded and (.observation.complete | not)'
[ ! -e "$parent/state/budget-home_summary_age_s.budget-alarm" ] || fail 'daily throttle was lost on recovery'
: > "$parent/data/secondmates.md"
check_summary "$recovered"
measure '.value == null and .exceeded == null and .observation.complete and .observation.routes == []'
[ ! -e "$parent/state/home-summary.json" ] || fail 'a standalone home auto-published a ledger'
pass 'recovery, partial coverage with a healthy sibling, and standalone homes are explicit'
