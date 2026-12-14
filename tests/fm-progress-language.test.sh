#!/usr/bin/env bash
# Covers the installation-language lookup behind fixed control copy (tr in
# bin/fm_progress.py): it follows the home's language file as it changes and
# decodes the Spanish catalog once per version of that file.
set -euo pipefail
# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-progress-language)
HOME_DIR="$TMP_ROOT/home"
mkdir -p "$HOME_DIR/config"

env -u FM_LANGUAGE FM_HOME="$HOME_DIR" python3 - "$ROOT" "$HOME_DIR" <<'PY' || fail "the language lookup broke"
import json, os, pathlib, sys
root, home = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
sys.path.insert(0, str(root / 'bin'))
import fm_progress
catalog = json.loads((root / 'locales/es.json').read_text(encoding='utf-8'))
message, translated = next((k, v) for k, v in catalog.items() if k != v)
language = home / 'config/language'

assert fm_progress.tr(message) == message, 'no language file must keep the English copy'
language.write_text('es\n')
assert fm_progress.tr(message) == translated, 'a Spanish home must translate'
language.write_text('en\n')
assert fm_progress.tr(message) == message, 'a later language change must apply in the same process'
language.write_text('es-MX\n')
assert fm_progress.tr(message) == translated, 'a regional tag must select the Spanish catalog'

reads = []
original = pathlib.Path.read_text
def counting(self, *args, **kwargs):
    reads.append(self.name)
    return original(self, *args, **kwargs)
pathlib.Path.read_text = counting
for _ in range(500):
    assert fm_progress.tr(message) == translated
pathlib.Path.read_text = original
assert 'es.json' not in reads, 'an unchanged catalog was decoded again: %d reads' % reads.count('es.json')
PY
pass "control copy follows the home language as it changes and decodes the catalog once per version"
