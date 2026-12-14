#!/usr/bin/env bash
# tests/fm-canonical-read-cache.test.sh - the canonical tasks-axi reader in
# bin/fm_delivery.py keeps parsed config and backlog text on disk. On 8 Dec
# separate processes started Node about 840 times an hour to parse the same
# unchanged text. A second process with the same text and reader reuses the
# answer; changed text, FM_CANONICAL_CACHE=0, or an unreadable entry parses.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
command -v tasks-axi >/dev/null && command -v node >/dev/null ||
  { printf 'SKIP: tasks-axi and node required\n'; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-canonical-read-cache)

test_parsed_text_is_reused_across_processes() {
  local dir="$TMP_ROOT/reuse" node out entry
  local first=$'# Backlog\n\n## In flight\n\n## Queued\n\n- [ ] alpha - First task\n\n## Done\n'
  local second=$'# Backlog\n\n## In flight\n\n## Queued\n\n- [ ] beta - Second task\n\n## Done\n'
  mkdir -p "$dir/tools"
  node=$(command -v node)
  cat > "$dir/tools/node" <<SH
#!/usr/bin/env bash
[ "\${1:-}" != --input-type=module ] || printf 'parse\n' >> "$dir/calls"
exec "$node" "\$@"
SH
  chmod +x "$dir/tools/node"
  read_board() {  # <text> [<FM_CANONICAL_CACHE>]
    PATH="$dir/tools:$PATH" XDG_CACHE_HOME="$dir/cache" FM_CANONICAL_CACHE="${2:-}" \
      python3 -B - "$ROOT/bin" "$1" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import fm_delivery
print(','.join(row['id'] for row in fm_delivery.canonical_read({'text': sys.argv[2]})))
PY
  }
  calls() { wc -l < "$dir/calls" 2>/dev/null | tr -d ' ' || echo 0; }

  out=$(read_board "$first") || fail "first read failed: $out"
  [ "$out" = alpha ] && [ "$(calls)" = 1 ] || fail "first read: $out after $(calls) parses"
  out=$(read_board "$first") || fail "second read failed: $out"
  [ "$out" = alpha ] || fail "the kept answer changed: $out"
  [ "$(calls)" = 1 ] || fail 'a second process parsed unchanged text again'
  out=$(read_board "$second") || fail "changed read failed: $out"
  [ "$out" = beta ] && [ "$(calls)" = 2 ] || fail "changed text was not parsed: $out after $(calls) parses"
  out=$(read_board "$first" 0) || fail "uncached read failed: $out"
  [ "$out" = alpha ] && [ "$(calls)" = 3 ] || fail "FM_CANONICAL_CACHE=0 reused an answer: $(calls) parses"
  for entry in "$dir/cache/firstmate/canonical-read"/*.json; do printf 'not json' > "$entry"; done
  out=$(read_board "$first") || fail "read over an unreadable entry failed: $out"
  [ "$out" = alpha ] && [ "$(calls)" = 4 ] || fail "an unreadable entry was trusted: $out after $(calls) parses"
  out=$(read_board "$first") || fail "repaired read failed: $out"
  [ "$(calls)" = 4 ] || fail 'the reparsed answer did not replace the unreadable entry'
  pass 'parsed board text is reused across processes until the text changes or the cache is off'
}

test_parsed_text_is_reused_across_processes
