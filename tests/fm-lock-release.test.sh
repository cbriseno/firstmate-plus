#!/usr/bin/env bash
# Portable process/protocol regression; all homes and the native endpoint are
# disposable. The real installed protocol is checked by the separate live guard.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# An isolated interpreter provides no script directory or PYTHONPATH.
for module in fm-codex-native-rpc.py fm-lock-transfer.py fm-lock-release.py; do
  python3 -IB -c 'import runpy, sys; runpy.run_path(sys.argv[1])' "$ROOT/bin/$module" \
    || fail "$module can load by path without bin on sys.path"
done
echo 'ok - lock release modules load by path in isolated Python'
scratch=$(fm_test_tmproot fm-lock-release)
if FM_HOME="$scratch/missing" FM_STATE_OVERRIDE="$scratch/missing/state" \
  bash "$ROOT/bin/fm-lock.sh" transfer --check-owner >/dev/null 2>&1; then
  fail 'a missing state directory passed the launch check'
fi
[ ! -e "$scratch/missing" ] || fail 'the launch check created a missing home'
if [ "${FM_LOCK_RELEASE_CASE:-}" != qualified ]; then
  python3 "$ROOT/tests/fixtures/lock-release-direct.py" "$ROOT" "$scratch" ||
    fail 'voluntary direct lock transfer regression'
fi
case "$(uname -s)" in
  Linux|Darwin) ;;
  *) echo 'ok - native shared-runtime lock release requires Linux or Darwin'; exit 0 ;;
esac
mkdir -p "$scratch/bin"
ln -s "$(command -v python3)" "$scratch/bin/codex"
"$scratch/bin/codex" -B "$ROOT/tests/fixtures/lock-release-runtime.py" app-server "$ROOT" "$scratch" \
  || fail 'supported lock release regression'
