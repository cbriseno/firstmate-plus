#!/usr/bin/env bash
# Exercise the same effective configuration contract through local sync and
# the remote sender and receiver, with SSH replaced by a loopback transport.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fixture=$(fm_test_tmproot fm-secondmate-effective)
code="$fixture/code"
primary="$fixture/primary"
local_mate="$fixture/local"
remote_mate="$fixture/remote"
output="$fixture/output"
mkdir -p "$code/bin" "$code/defaults/config" "$primary/config" "$primary/data" \
  "$local_mate/config" "$remote_mate/config"
ln -s "$ROOT/bin/"* "$code/bin/"
rm -f -- "$code/bin/fm-on.sh"

export FM_TEST_INHERIT_REMOTE_HOME="$remote_mate"
export FM_TEST_INHERIT_TRACE="$fixture/transport"
export FM_ROOT_OVERRIDE="$code"
cat > "$code/bin/fm-on.sh" <<'EOF'
#!/usr/bin/env bash
set -eu
if [ "$1" = --stdin ]; then shift; fi
[ "$1" = remote ] && [ "$2" = fm-remote-inherit.sh ]
shift
printf '%s\n' "$3" >> "$FM_TEST_INHERIT_TRACE"
if [ "${FM_TEST_INHERIT_FAIL:-}" = "$3" ]; then exit 255; fi
case "${FM_TEST_INHERIT_LEGACY:-}:$2" in
  1:managed-*) exit 2 ;;
esac
command=$1
shift
FM_HOME="$FM_TEST_INHERIT_REMOTE_HOME" exec "${BASH_SOURCE[0]%/*}/$command" "$@"
EOF
chmod +x "$code/bin/fm-on.sh"
printf '%s\n' "- remote - Remote fixture (host: test-mac; root: $code; home: $remote_mate; scope: Test; projects: none; added 2026-12-08)" \
  > "$primary/data/secondmates.md"

# shellcheck source=bin/fm-config-inherit-lib.sh
. "$code/bin/fm-config-inherit-lib.sh"

sync_mate() {
  local mate=$1 generation=$2 FM_INHERITABLE_CONFIG=$FM_INHERITABLE_CONFIG
  if [ "$generation" -gt 1 ]; then
    FM_INHERITABLE_CONFIG='crew-dispatch.json codex-approval-mode codex-context-windows.json language auto-land planning-mode status-archive'
  fi
  export FM_INHERITABLE_CONFIG
  if [ "$mate" = "$local_mate" ]; then
    propagate_secondmate_inheritance "$primary" "$mate" > "$output" 2>&1
  else
    FM_HOME="$primary" FM_REMOTE_INHERIT_PUSH_JOBS=1 \
      "$code/bin/fm-remote-inherit-push.sh" remote "$generation" > "$output" 2>&1
  fi
}

printf 'codex\n' > "$code/defaults/config/crew-harness"
printf '{"model":1000000}\n' > "$code/defaults/config/codex-context-windows.json"
printf '{"thresholds":{"worker":{"codex":{"tokens":300000}}}}\n' > "$code/defaults/config/relay-lite.json"
printf '{"default":{"harness":"codex"}}\n' > "$code/defaults/config/crew-dispatch.json"
printf 'on\n' > "$code/defaults/config/auto-land"
printf 'native\n' > "$code/defaults/config/planning-mode"
: > "$code/defaults/config/status-archive"
printf 'es\n' > "$primary/config/language"
printf 'tmux\n' > "$primary/config/backend"
printf 'primary-machine-endpoint\n' > "$primary/config/lavish-axi-host"
printf 'primary-account\n' > "$primary/config/codex-account"
printf 'never\n' > "$primary/config/codex-approval-mode"
printf '{"thresholds":{"worker":{"codex":{"tokens":301000}}}}\n' > "$primary/config/relay-lite.json"

for mate in "$local_mate" "$remote_mate"; do
  printf 'herdr\n' > "$mate/config/backend"
  printf 'secondmate-machine-endpoint\n' > "$mate/config/lavish-axi-host"
  printf 'secondmate-account\n' > "$mate/config/codex-account"
  if [ "$mate" = "$remote_mate" ]; then
    python3 -I "$code/bin/fm-config-defaults.py" "$code" "$mate/config" ||
      fail 'factory applicator could not prepare the existing installation'
  fi
  sync_mate "$mate" 1 || fail "initial effective sync failed: $(cat "$output")"
  for source in "$code/defaults/config/"*; do
    if [ -f "$primary/config/${source##*/}" ]; then
      source="$primary/config/${source##*/}"
    fi
    cmp -s "$source" "$mate/config/${source##*/}" || fail "missing factory setting ${source##*/}"
  done
  cmp -s "$primary/config/language" "$mate/config/language" || fail "language was not inherited"
  cmp -s "$primary/config/codex-approval-mode" "$mate/config/codex-approval-mode" || fail "approval mode was not inherited"
  assert_grep 'herdr' "$mate/config/backend" 'runtime backend was propagated across homes'
  assert_grep 'secondmate-machine-endpoint' "$mate/config/lavish-axi-host" 'endpoint was propagated across homes'
  assert_grep 'secondmate-account' "$mate/config/codex-account" 'account pin was propagated across homes'
done
pass 'local and remote secondmates inherit the effective factory values and keep machine-local settings'

printf '{"model":2000000}\n' > "$code/defaults/config/codex-context-windows.json"
for mate in "$local_mate" "$remote_mate"; do
  printf 'operator-private-value\n' > "$mate/config/language"
  printf ' { "default": { "harness": "codex" } }\n' > "$mate/config/crew-dispatch.json"
  printf 'operator-mode\n' > "$mate/config/planning-mode"
done
printf 'es-MX\n' > "$primary/config/language"
: > "$primary/config/auto-land"
printf '{"model":512000}\n' > "$primary/config/codex-context-windows.json"

for mate in "$local_mate" "$remote_mate"; do
  sync_mate "$mate" 2 || fail "sync after a local edit failed: $(cat "$output")"
  assert_grep 'operator-private-value' "$mate/config/language" 'sync replaced an operator edit'
  assert_grep 'configuration divergence: config/language' "$output" 'operator divergence was not reported'
  assert_no_grep 'operator-private-value' "$output" 'warning exposed the secondmate value'
  assert_no_grep 'es-MX' "$output" 'warning exposed the primary value'
  assert_no_grep 'configuration divergence: config/crew-dispatch.json' "$output" 'JSON formatting warned as divergence'
  [ -f "$mate/config/auto-land" ] && [ ! -s "$mate/config/auto-land" ] ||
    fail 'an explicitly empty primary file fell back to the factory value'
  cmp -s "$primary/config/codex-context-windows.json" "$mate/config/codex-context-windows.json" ||
    fail 'a managed destination did not follow the primary edit'
  python3 -I "$code/bin/fm-config-defaults.py" "$code" "$mate/config" > "$output" 2>&1 ||
    fail 'factory reapplication failed'
  assert_grep '512000' "$mate/config/codex-context-windows.json" 'factory update replaced an inherited value'
  assert_grep 'operator-mode' "$mate/config/planning-mode" 'factory update replaced an operator edit'
  assert_no_grep 'config/codex-context-windows.json' "$output" 'factory update repeated a warning for inherited configuration'
  assert_no_grep 'config/planning-mode' "$output" 'factory update repeated a warning for an operator edit already tracked by sync'
  sync_mate "$mate" 3 || fail "repeat sync failed: $(cat "$output")"
  assert_no_grep 'configuration divergence' "$output" 'repeat sync emitted the same warning'
done
pass 'shared config updates managed values and reports only new, meaningful divergences'

rm -f "$primary/config/codex-approval-mode"
rm -f "$primary/config/codex-context-windows.json"
ln -s "$fixture/missing" "$primary/config/codex-context-windows.json"
for mate in "$local_mate" "$remote_mate"; do
  if sync_mate "$mate" 4; then
    fail 'existing unreadable primary setting was accepted as absence'
  fi
  grep -Eq 'error:.*codex-context-windows.json' "$output" || fail 'source error did not identify the setting'
  assert_grep '512000' "$mate/config/codex-context-windows.json" 'source error applied a factory fallback'
done
rm -f "$primary/config/codex-context-windows.json"

if FM_TEST_INHERIT_FAIL=config/codex-context-windows.json sync_mate "$remote_mate" 5; then
  fail 'interrupted remote transfer reported success'
fi
assert_grep '512000' "$remote_mate/config/codex-context-windows.json" 'failed transfer altered the remote setting'

for mate in "$local_mate" "$remote_mate"; do
  rm -f "$mate/config/language" "$mate/config/planning-mode"
  sync_mate "$mate" 5 || fail "recovery sync failed: $(cat "$output")"
  cmp -s "$code/defaults/config/codex-context-windows.json" "$mate/config/codex-context-windows.json" ||
    fail 'proven primary absence did not restore the factory fallback'
  [ ! -e "$mate/config/codex-approval-mode" ] || fail 'proven absence kept a previously inherited setting'
  cmp -s "$primary/config/language" "$mate/config/language" || fail 'destination did not converge after removing the override'
  assert_no_grep 'configuration divergence' "$output" 'converged destination still warned'
done
pass 'source errors preserve destinations and both placements converge after repair and retry'

for mate in "$local_mate" "$remote_mate"; do
  printf 'ES_mx\n' > "$mate/config/language"
  sync_mate "$mate" 6 || fail "sync with an equivalent language tag failed: $(cat "$output")"
  assert_grep 'ES_mx' "$mate/config/language" 'sync replaced an equivalent operator language tag'
  assert_no_grep 'configuration divergence' "$output" 'equivalent language settings triggered a warning'
done
pass 'different spellings of the same effective language keep the operator value without a warning'

if FM_TEST_INHERIT_LEGACY=1 sync_mate "$remote_mate" 7; then
  fail 'a legacy remote receiver accepted the managed transfer'
fi
assert_grep 'remote config receiver needs an update' "$output" 'legacy rejection did not identify the upgrade needed'
assert_grep '2000000' "$remote_mate/config/codex-context-windows.json" 'legacy receiver changed the destination'
pass 'a mixed-version remote route refuses writes without the managed receiver'

for mate in "$local_mate" "$remote_mate"; do
  selected=$(FM_HOME="$mate" FM_CONFIG_OVERRIDE="$mate/config" \
    python3 -I "$code/bin/fm-configuration.py" show) || fail 'could not inspect the current preference'
  version=$(jq -er '.[] | select(.name == "planning-mode") | .local_version' <<< "$selected")
  printf 'native\n' | FM_HOME="$mate" FM_CONFIG_OVERRIDE="$mate/config" \
    python3 -I "$code/bin/fm-configuration.py" set planning-mode --expect "$version" ||
    fail 'could not pin the inherited planning mode as a local preference'
  printf 'off\n' > "$mate/config/status-archive"
  printf 'es-CA\n' > "$mate/config/language"
done
printf 'speckit\n' > "$primary/config/planning-mode"
for mate in "$local_mate" "$remote_mate"; do
  sync_mate "$mate" 8 || fail "sync after pinning a local preference failed: $(cat "$output")"
  assert_equals native "$(cat "$mate/config/planning-mode")" 'sync replaced an explicit same-value pin'
  assert_grep 'configuration divergence: config/planning-mode' "$output" 'the planning mode difference did not warn'
  assert_grep 'configuration divergence: config/status-archive' "$output" 'the archive opt-out did not warn'
  assert_grep 'configuration divergence: config/language' "$output" 'different regional language tags did not warn'
done
pass 'sync preserves explicit overrides and warns on effective archive and chat language differences'

python3 -I - "$code/bin/fm-config-inherit-managed.py" "$fixture" <<'PY' ||
import json
from pathlib import Path
import runpy
import sys

module = runpy.run_path(sys.argv[1])
apply = module["apply"]
defaults = module["defaults"]
sync_dir = defaults.sync_dir
root = Path(sys.argv[2])
destination = root / "recovery" / "config" / "language"
receipt = defaults.inheritance_receipt(destination.parent, destination.name)
source = root / "recovery-primary"


def update(value, generation):
    source.write_bytes(value)
    return apply(destination, source, generation)


def interrupt(value, generation, after_write):
    def fail_at_boundary(directory):
        pending = json.loads(receipt.read_text()).get("pending")
        if pending and (destination.read_bytes() == value) == after_write:
            raise OSError("interrupted config write")
        sync_dir(directory)

    defaults.sync_dir = fail_at_boundary
    try:
        update(value, generation)
    except OSError as error:
        assert str(error) == "interrupted config write"
    else:
        raise AssertionError("did not reach the publication boundary")
    finally:
        defaults.sync_dir = sync_dir


(root / "recovery").mkdir()
assert update(b"es", 1) == "pushed"
interrupt(b"es-MX", 2, after_write=True)
assert update(b"es-MX", 2) == "pushed"
assert update(b"es-CA", 3) == "pushed"
interrupt(b"en", 4, after_write=False)
destination.write_bytes(b"en")
assert update(b"es-MX", 5) == "diverged"
assert destination.read_bytes() == b"en"
PY
  fail 'interrupted publication did not distinguish inherited and operator-owned bytes'
pass 'publication retry recognizes its own inode and preserves independently edited bytes'
