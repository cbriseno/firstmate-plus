#!/usr/bin/env bash
# Real Git archive and restore with separate HEAD, index and working bytes.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

tmp=$(fm_test_tmproot fm-worktree-custody)
repo="$tmp/repo"
original="$tmp/old copy"
replacement="$tmp/new copy"
ref=refs/firstmate/archive/hogar/tarea
custody="$ROOT/bin/fm-worktree-custody.py"

git init -qb main "$repo" || fail 'init'
fm_git_config_identity "$repo"
printf 'base\n' > "$repo/partial"
printf 'delete\n' > "$repo/removed"
printf 'old leaf\n' > "$repo/becomes-directory"
mkdir "$repo/becomes-file"
printf 'old child\n' > "$repo/becomes-file/child"
git -C "$repo" add -A || fail 'stage base'
git -C "$repo" commit -qm base || fail 'base'
git -C "$repo" worktree add -qb worker "$original" || fail 'original copy'
printf 'commit\n' > "$original/local-commit"
git -C "$original" add local-commit || fail 'stage worker commit'
git -C "$original" commit -qm worker || fail 'worker commit'
head=$(git -C "$original" rev-parse HEAD)
printf 'indexed\n' > "$original/partial"
git -C "$original" add partial || fail 'stage'
printf 'working\n' > "$original/partial"
rm -- "$original/removed" "$original/becomes-directory" "$original/becomes-file/child"
rmdir "$original/becomes-file"
mkdir "$original/becomes-directory"
printf 'replacement file\n' > "$original/becomes-file"
printf 'replacement directory\n' > "$original/becomes-directory/child"
local_name=$'local file\nwith newline'
printf 'local\000bytes\n' > "$original/$local_name"
chmod +x "$original/$local_name"
ln -s partial "$original/local-link"
git -C "$original" update-index --split-index || fail 'split index'
git -C "$original" status --porcelain=v1 -z > "$tmp/status"
git -C "$original" diff --cached --binary > "$tmp/index.patch"
git -C "$original" diff --binary > "$tmp/working.patch"

oid=$(python3 "$custody" archive "$original" "$ref") || fail 'save'
assert_equals "$head" "$(git -C "$repo" rev-parse "$ref^")" 'archive does not retain the original HEAD'
assert_equals "$head" "$(git -C "$repo" rev-parse worker)" 'archive moved the worker branch'
assert_equals "$oid" "$(git -C "$repo" rev-parse "$ref")" 'archive ref not readable from the common repo'
python3 "$custody" verify "$original" "$oid" || fail 'verify before return'
printf 'changed later\n' > "$original/partial"
if python3 "$custody" verify "$original" "$oid" > "$tmp/verify" 2>&1; then
  fail 'verification authorized discarding a change made after capture'
fi
assert_grep 'changed since capture' "$tmp/verify" 'verification lost its cause'
printf 'working\n' > "$original/partial"
python3 "$custody" verify "$original" "$oid" || fail 'worktree returned to the captured state'
git -C "$repo" worktree remove --force "$original" || fail 'return original copy'
git -C "$repo" worktree add -q --detach "$replacement" main || fail 'replacement copy'
python3 "$custody" restore "$replacement" "$oid" || fail 'restore'
assert_equals 'worker' "$(git -C "$replacement" branch --show-current)" 'original branch was not reattached'
assert_equals "$head" "$(git -C "$replacement" rev-parse HEAD)" 'restored HEAD differs'
git -C "$replacement" status --porcelain=v1 -z > "$tmp/restored.status"
git -C "$replacement" diff --cached --binary > "$tmp/restored-index.patch"
git -C "$replacement" diff --binary > "$tmp/restored-working.patch"
cmp -s "$tmp/status" "$tmp/restored.status" || fail 'restored status differs'
cmp -s "$tmp/index.patch" "$tmp/restored-index.patch" || fail 'restored index differs'
cmp -s "$tmp/working.patch" "$tmp/restored-working.patch" || fail 'restored working changes differ'
printf 'local\000bytes\n' | cmp -s - "$replacement/$local_name" || fail 'restored untracked bytes differ'
[ -x "$replacement/$local_name" ] || fail 'restored untracked executable bit missing'
assert_equals partial "$(readlink "$replacement/local-link")" 'restored symlink differs'
assert_equals 'replacement file' "$(cat "$replacement/becomes-file")" 'directory replacement lost'
assert_equals 'replacement directory' "$(cat "$replacement/becomes-directory/child")" 'file replacement lost'
pass 'archive and restore preserve commits, split index, working bytes, modes and symlinks'

git -C "$repo" worktree remove --force "$replacement" || fail 'return replacement'
main=$(git -C "$repo" rev-parse main)
git -C "$repo" update-ref refs/heads/worker "$main" "$head" || fail 'advance worker branch'
git -C "$repo" worktree add -q --detach "$replacement" main || fail 'another replacement'
python3 "$custody" restore "$replacement" "$oid" || fail 'restore with moved branch'
assert_equals '' "$(git -C "$replacement" branch --show-current)" 'restore attached to a moved branch'
assert_equals "$head" "$(git -C "$replacement" rev-parse HEAD)" 'detached restore lost the archived commit'
assert_equals "$main" "$(git -C "$repo" rev-parse worker)" 'restore moved the current task branch'
pass 'a moved branch and the archived HEAD both survive resume'

printf 'intent\n' > "$replacement/intent"
git -C "$replacement" add -N intent || fail 'intent-to-add'
intent_ref=$ref-intent
intent_oid=$(python3 "$custody" archive "$replacement" "$intent_ref") || fail 'capture intent-to-add'
transport="$tmp/ref transport"
git init -qb main "$transport" || fail 'transport init'
git -C "$transport" fetch -q --no-tags "$repo" "$intent_ref:$intent_ref" || fail 'fetch only archive ref'
git -C "$transport" gc --prune=now || fail 'prune transport objects'
git -C "$transport" checkout -q --detach "$intent_ref^" || fail 'transport base'
python3 "$custody" restore "$transport" "$intent_oid" || fail 'restore from ref alone'
assert_equals 'intent' "$(cat "$transport/intent")" 'intent-to-add working bytes lost'
assert_equals "$(git -C "$replacement" ls-files --stage intent)" \
  "$(git -C "$transport" ls-files --stage intent)" 'intent-to-add entry changed in transport'
assert_equals "$(git -C "$replacement" ls-files --debug intent | sed -n 's/.*flags: //p')" \
  "$(git -C "$transport" ls-files --debug intent | sed -n 's/.*flags: //p')" 'intent-to-add flag changed in transport'
pass 'only the archive ref is required to recover the index flags and object graph'

conflict_repo="$tmp/conflict"
git init -qb main "$conflict_repo" || fail 'conflict repository'
fm_git_config_identity "$conflict_repo"
printf 'base\n' > "$conflict_repo/file"
git -C "$conflict_repo" add file || fail 'stage conflict base'
git -C "$conflict_repo" commit -qm base || fail 'commit conflict base'
printf 'stashed change\n' > "$conflict_repo/file"
git -C "$conflict_repo" stash push -q || fail 'stash other side'
stash_blob=$(git -C "$conflict_repo" rev-parse stash:file) || fail 'locate stashed blob'
printf 'committed change\n' > "$conflict_repo/file"
git -C "$conflict_repo" commit -qam other || fail 'commit our side'
if git -C "$conflict_repo" stash apply > "$tmp/conflict.log" 2>&1; then
  fail 'stash fixture did not produce a conflict'
fi
printf 'resolved\n' > "$conflict_repo/file"
git -C "$conflict_repo" add file || fail 'stage the resolution'
git -C "$conflict_repo" stash clear || fail 'drop the original stash'
git -C "$conflict_repo" update-index --split-index || fail 'split index with resolve-undo'
undo=$(git -C "$conflict_repo" ls-files --resolve-undo) || fail 'find resolve-undo entries'
assert_contains "$undo" "$stash_blob" 'resolve-undo fixture did not retain the stashed OID'
conflict_ref=$ref-conflict
conflict_oid=$(python3 "$custody" archive "$conflict_repo" "$conflict_ref") || fail 'archive resolved conflict'
python3 "$custody" verify "$conflict_repo" "$conflict_oid" || fail 'verify resolved conflict'
conflict_copy="$tmp/conflict ref only"
git init -qb main "$conflict_copy" || fail 'conflict transport init'
git -C "$conflict_copy" fetch -q --no-tags "$conflict_repo" "$conflict_ref:$conflict_ref" || fail 'transport only the conflict archive'
git -C "$conflict_copy" gc --prune=now || fail 'prune transported conflict'
git -C "$conflict_copy" checkout -q --detach "$conflict_ref^" || fail 'conflict replacement base'
python3 "$custody" restore "$conflict_copy" "$conflict_oid" || fail 'restore resolved conflict'
assert_equals "$undo" "$(git -C "$conflict_copy" ls-files --resolve-undo)" 'resolve-undo OIDs changed during transport'
git -C "$conflict_copy" checkout -m -- file || fail 'cannot recreate the conflict from the transported index'
assert_equals 'stashed change' "$(git -C "$conflict_copy" show :3:file)" 'lost the stashed side of the conflict'

object="$conflict_repo/.git/objects/${stash_blob:0:2}/${stash_blob:2}"
mv "$object" "$tmp/missing-conflict-blob" || fail 'make one resolve-undo object unavailable'
if python3 "$custody" archive "$conflict_repo" "$ref-incomplete" > "$tmp/refusal" 2>&1; then
  fail 'archive accepted a missing resolve-undo object'
fi
assert_grep 'resolve-undo' "$tmp/refusal" 'missing object refusal did not identify resolve-undo'
if git -C "$conflict_repo" show-ref --verify --quiet "$ref-incomplete"; then
  fail 'a ref was published for an incomplete index'
fi
assert_equals "$undo" "$(git -C "$conflict_repo" ls-files --resolve-undo)" 'refusal changed the original conflict index'
pass 'an archive ref retains resolve-undo through transport and refuses missing objects'

printf 'ignored-local\n' > "$replacement/.gitignore"
printf 'fixture local data\n' > "$replacement/ignored-local"
if python3 "$custody" archive "$replacement" "$ref-ignored" > "$tmp/refusal" 2>&1; then
  fail 'archive would hand off or discard an ignored local file'
fi
assert_grep 'ignored local data' "$tmp/refusal" 'missing ignored-data refusal'
assert_equals 'fixture local data' "$(cat "$replacement/ignored-local")" 'ignored local file changed'
rm -- "$replacement/ignored-local"
git init -qb main "$replacement/nested" || fail 'cannot prepare nested repo'
fm_git_config_identity "$replacement/nested"
git -C "$replacement/nested" commit --allow-empty -qm private || fail 'nested commit'
nested=$(git -C "$replacement/nested" rev-parse HEAD)
printf 'additional nested changes\n' > "$replacement/nested/local"
if python3 "$custody" archive "$replacement" "$ref-nested" > "$tmp/refusal" 2>&1; then
  fail 'archive would discard or hand off an embedded Git project'
fi
assert_equals "$nested" "$(git -C "$replacement/nested" rev-parse HEAD)" 'nested commit changed'
assert_equals 'additional nested changes' "$(cat "$replacement/nested/local")" 'nested work changed'
pass 'ignored files and nested repositories prevent automatic retirement before cleanup'

filtered="$tmp/filtered"
filter_copy="$tmp/filtered copy"
git init -qb main "$filtered" || fail 'filtered repository'
fm_git_config_identity "$filtered"
git -C "$filtered" config filter.fixture.clean 'sed s/^work:/index:/' || fail 'clean filter'
git -C "$filtered" config filter.upper.clean 'tr a-z A-Z' || fail 'case-normalizing filter'
printf 'filtered filter=fixture\ninvisible filter=upper\n' > "$filtered/.gitattributes"
printf 'index:base\n' > "$filtered/filtered"
printf 'SAME\n' > "$filtered/invisible"
git -C "$filtered" add -A || fail 'stage filtered base'
git -C "$filtered" commit -qm filtered || fail 'commit filtered base'
printf 'work:staged\n' > "$filtered/filtered"
git -C "$filtered" add filtered || fail 'stage through filter'
printf 'work:unstaged\n' > "$filtered/filtered"
printf 'same\n' > "$filtered/invisible"
assert_equals '' "$(git -C "$filtered" status --porcelain -- invisible)" 'fixture did not hide the raw change from Git status'
filter_oid=$(python3 "$custody" archive "$filtered" "$ref-filter") || fail 'capture filtered bytes'
git -C "$filtered" worktree add -q --detach "$filter_copy" HEAD || fail 'filtered replacement'
filter_head=$(git -C "$filter_copy" rev-parse HEAD)
python3 "$custody" verify-clean-copy "$filter_copy" "$filter_head" || fail 'clean detached copy was not releasable'
printf 'same\n' > "$filter_copy/invisible"
assert_equals '' "$(git -C "$filter_copy" status --porcelain)" 'release fixture must look clean to Git'
if python3 "$custody" verify-clean-copy "$filter_copy" "$filter_head" 2> "$tmp/filtered.err"; then
  fail 'cleanup would discard bytes hidden by the filter'
fi
assert_grep 'working bytes differ' "$tmp/filtered.err" 'release was not refused on the raw content difference'
assert_equals 'same' "$(cat "$filter_copy/invisible")" 'verification rewrote hidden bytes'
printf 'SAME\n' > "$filter_copy/invisible"
pass 'a clean filter cannot authorize release of a changed worker copy'
python3 "$custody" restore "$filter_copy" "$filter_oid" || fail 'restore filtered bytes'
assert_equals 'index:staged' "$(git -C "$filter_copy" show :filtered)" 'clean filter affected restored index'
assert_equals 'work:unstaged' "$(cat "$filter_copy/filtered")" 'restored bytes passed through clean filter'
assert_equals 'same' "$(cat "$filter_copy/invisible")" 'restore omitted working bytes masked by Git status'
pass 'a clean filter cannot conflate restored index and disk bytes'

printf 'later staged intent\n' > "$filtered/intent"
intent_later_oid=$(python3 "$custody" archive "$filtered" "$ref-later-intent") || fail 'capture pre-intent bytes'
before_tree=$(git -C "$filtered" write-tree) || fail 'read original staged tree'
git -C "$filtered" add -N intent || fail 'add intent after checkpoint'
assert_equals "$before_tree" "$(git -C "$filtered" write-tree)" 'fixture changed the staged tree'
if python3 "$custody" return-progress "$filtered" "$intent_later_oid" > "$tmp/refusal" 2>&1; then
  fail 'interrupted return accepted changed index flags with the same staged tree'
fi
pass 'interrupted return checks the full index even when its staged tree is unchanged'

python3 -B - "$ROOT/bin/fm-worker-processes.py" "$tmp" <<'PY' || fail 'Darwin archive absence proof'
import importlib.util
from pathlib import Path
import sys

spec = importlib.util.spec_from_file_location('process_scope', sys.argv[1])
worker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(worker)
meta = Path(sys.argv[2]) / 'parked.meta'
scope = f'{meta.parent.resolve()}/parked:gen'
meta.write_text(f'process_scope={scope}\nspawn_gen=gen\n')
sys.platform = 'darwin'
sys.argv = [spec.origin, 'archive-gone', str(meta)]
worker.snapshot = lambda: {72178: (1, 'fixture identity')}
worker.process_gone = lambda pid: False
worker.darwin_process_args = lambda pid: ('worker', [], [b'FM_WORKER_PROCESS_SCOPE=' + scope.encode()])
assert worker.main() == 1
def unreadable(pid):
    raise PermissionError('fixture: process identity unreadable')
worker.darwin_process_args = unreadable
assert worker.main() == 2
worker.process_gone = lambda pid: True
assert worker.main() == 0
PY
pass 'Darwin archive absence distinguishes a known writer, unknown identity and exited process'

printf 'one\n' > "$filtered/Case"
printf 'two\n' > "$filtered/case"
if [ ! "$filtered/Case" -ef "$filtered/case" ]; then
  case_oid=$(python3 "$custody" archive "$filtered" "$ref-case") || fail 'capture distinct names'
  git -C "$filtered" worktree remove --force "$filter_copy" || fail 'return filtered fixture'
  git -C "$filtered" worktree add -q --detach "$filter_copy" HEAD || fail 'another filtered replacement'
  git -C "$filtered" config core.ignoreCase true || fail 'simulate case-insensitive destination'
  if python3 "$custody" restore "$filter_copy" "$case_oid" > "$tmp/refusal" 2>&1; then
    fail 'restore accepted colliding path spellings'
  fi
  assert_grep 'names collide' "$tmp/refusal" 'missing case collision explanation'
  assert_equals '' "$(git -C "$filter_copy" status --porcelain)" 'case collision dirtied the replacement'
  pass 'the case-insensitive macOS fixture refuses a collision before restoring'
else
  printf 'skip: this filesystem cannot create the distinct path spellings needed by the fixture\n'
fi
