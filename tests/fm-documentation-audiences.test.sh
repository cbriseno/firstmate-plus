#!/usr/bin/env bash
# Test the documentation inventory and its enforcement in local Firstmate landings.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CHECK="$ROOT/bin/fm-doc-audience-check.sh"
INVENTORY="$ROOT/docs/documentation-audiences.json"
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/fm-doc-audiences.XXXXXX") || exit 1
trap 'fm_test_remove_tree "$TMP_ROOT"' EXIT

run_expect_failure() {
  local expected=$1
  shift
  local out rc
  set +e
  out=$("$@" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "expected failure containing '$expected'"
  assert_contains "$out" "$expected" "failure did not explain '$expected'"
}

mutate_inventory() {
  local source=$1 destination=$2 mode=$3
  python3 - "$source" "$destination" "$mode" <<'PY'
import json
import sys
from pathlib import Path

source, destination, mode = map(Path, sys.argv[1:])
data = json.loads(source.read_text(encoding="utf-8"))
if mode.name == "duplicate":
    data["surfaces"].append(dict(data["surfaces"][0]))
elif mode.name == "bad-setup-audience":
    for entry in data["surfaces"]:
        if entry["path"] == "docs/platforms.md":
            entry["audience"] = "maintainer-verification"
            break
elif mode.name == "missing-owner-pointer":
    data["requiredOwnerPointers"][0] = {
        "source": "README.md",
        "target": "docs/sessionstart-nudge.md",
    }
elif mode.name == "shrink-scope":
    data["scope"]["trackedPatterns"] = ["README.md"]
else:
    raise SystemExit(f"unknown mode: {mode.name}")
destination.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
PY
}

test_repository_inventory_passes() {
  local out
  out=$("$CHECK") || fail "repository documentation audience check failed"
  assert_contains "$out" "fm-doc-audience-check: ok surfaces=" \
    "audience check did not report exact surface coverage"
  assert_contains "$out" "local_links=" \
    "audience check did not report local-link validation"
  pass "documentation inventory classifies every maintained prose surface exactly once"
}

test_duplicate_and_setup_classification_fail() {
  local duplicate="$TMP_ROOT/duplicate.json"
  local bad_setup="$TMP_ROOT/bad-setup.json"
  local shrink_scope="$TMP_ROOT/shrink-scope.json"
  mutate_inventory "$INVENTORY" "$duplicate" duplicate
  mutate_inventory "$INVENTORY" "$bad_setup" bad-setup-audience
  mutate_inventory "$INVENTORY" "$shrink_scope" shrink-scope
  run_expect_failure "surfaces classified more than once" \
    "$CHECK" --inventory "$duplicate"
  run_expect_failure "README setup target docs/platforms.md has disallowed audience" \
    "$CHECK" --inventory "$bad_setup"
  run_expect_failure "scope.trackedPatterns must match the fixed maintained-prose scope" \
    "$CHECK" --inventory "$shrink_scope"
  pass "classification, setup routing, and maintained-prose scope fail safely"
}

test_required_pointer_fails() {
  local missing_pointer="$TMP_ROOT/missing-pointer.json"
  mutate_inventory "$INVENTORY" "$missing_pointer" missing-owner-pointer
  run_expect_failure "required owner pointer missing" \
    "$CHECK" --inventory "$missing_pointer"
  pass "required documentation owner pointers cannot silently disappear"
}

write_fixture_inventory() {
  local repo=$1
  cat > "$repo/docs/documentation-audiences.json" <<'JSON'
{
  "version": 1,
  "scope": {"trackedPatterns": ["*.md", "*.mdx", "*.rst", "*.txt", "docs/examples/*"]},
  "allowedAudiences": ["public-product", "operator-current", "maintainer-verification"],
  "setupAudiences": ["public-product", "operator-current"],
  "readmeSetupTargets": ["docs/setup.md"],
  "requiredOwnerPointers": [
    {"source": "README.md", "target": "docs/policy.md"}
  ],
  "surfaces": [
    {"path": "README.md", "audience": "public-product"},
    {"path": "docs/evidence.md", "audience": "maintainer-verification"},
    {"path": "docs/policy.md", "audience": "operator-current"},
    {"path": "docs/setup.md", "audience": "operator-current"}
  ]
}
JSON
}

test_local_links_and_no_keyword_heuristic() {
  local repo="$TMP_ROOT/fixture"
  mkdir -p "$repo/docs"
  git -C "$repo" init -q
  printf '%s\n' '[Setup](docs/setup.md) [Policy](docs/policy.md)' > "$repo/README.md"
  printf '%s\n' '# Setup' > "$repo/docs/setup.md"
  printf '%s\n' '# Policy' > "$repo/docs/policy.md"
  cat > "$repo/docs/evidence.md" <<'MD'
# Incident verification on 2026-07-23

```sh
/tmp/task-worktree/bin/tool --version
```

Observed version 1.2.3 on branch `fm/example`.
MD
  write_fixture_inventory "$repo"
  git -C "$repo" add README.md docs
  "$CHECK" --root "$repo" >/dev/null \
    || fail "structural checker rejected legitimate maintainer evidence prose"

  printf '%s\n' '[Setup](docs/setup.md) [Policy](docs/policy.md) [Broken](docs/missing.bin)' \
    > "$repo/README.md"
  git -C "$repo" add README.md
  run_expect_failure "unresolved local link" "$CHECK" --root "$repo"
  pass "local links resolve while dates, versions, commands, and incident prose remain semantically reviewed"
}

make_landing_repo() {
  local page
  repo="$TMP_ROOT/$1/project"
  fm_home="$TMP_ROOT/$1/home"
  mkdir -p "$repo/bin" "$repo/docs" "$fm_home/data" "$fm_home/state" "$fm_home/config"
  git -C "$repo" init -qb main || fail "could not create the landing repo"
  git -C "$repo" config user.name Test
  git -C "$repo" config user.email test@example.invalid
  printf '#!/usr/bin/env bash\nexit 0\n' > "$repo/bin/fm-guard.sh"
  chmod +x "$repo/bin/fm-guard.sh"
  printf '%s\n' '[Setup](docs/setup.md) [Policy](docs/policy.md)' > "$repo/README.md"
  for page in setup policy evidence; do
    printf '# %s\n' "$page" > "$repo/docs/$page.md"
  done
  printf 'sample data\n' > "$repo/example.dat"
  write_fixture_inventory "$repo"
  git -C "$repo" add -A
  git -C "$repo" commit -qm base || fail "could not commit the documentation baseline"
  git -C "$repo" branch local
  git -C "$repo" checkout -qb fm/docs
  printf 'project=%s\nmode=local-only\nbranch=fm/docs\n' "$repo" > "$fm_home/state/docs.meta"
  printf 'done [at=1]: ready in branch fm/docs\n' > "$fm_home/state/docs.status"
  touch "$fm_home/config/local-operation"
}

land_docs() {
  FM_HOME="$fm_home" FM_ROOT_OVERRIDE="$repo" FM_DATA_OVERRIDE="$fm_home/data" \
    FM_STATE_OVERRIDE="$fm_home/state" FM_CONFIG_OVERRIDE="$fm_home/config" \
    "$ROOT/bin/fm-merge-local.sh" --expect-head "$1" docs
}

test_classified_delivery_lands_on_main_and_local() {
  local repo fm_home tip main_before local_before out
  make_landing_repo classified
  printf '# New guide\n' > "$repo/docs/guide.md"
  jq '.surfaces += [{"path":"docs/guide.md","audience":"operator-current"}]' \
    "$repo/docs/documentation-audiences.json" > "$repo/inventory.tmp" || fail "could not classify the guide"
  mv "$repo/inventory.tmp" "$repo/docs/documentation-audiences.json"
  git -C "$repo" add docs
  git -C "$repo" commit -qm 'Add classified guide'
  tip=$(git -C "$repo" rev-parse HEAD)
  git -C "$repo" checkout -q local
  printf 'private configuration\n' > "$repo/private.conf"
  git -C "$repo" add private.conf
  git -C "$repo" commit -qm 'Private overlay'
  main_before=$(git -C "$repo" rev-parse main)
  local_before=$(git -C "$repo" rev-parse local)
  "$CHECK" --root "$repo" >/dev/null || fail "baseline documentation is invalid"
  out=$(land_docs "$tip" 2>&1) || fail "classified delivery refused: $out"
  [ "$main_before" != "$tip" ] || fail "delivery did not advance the baseline"
  [ "$(git -C "$repo" rev-parse main)" = "$tip" ] || fail "main did not land the reviewed commit"
  [ "$(git -C "$repo" rev-parse fm/docs)" = "$tip" ] || fail "delivery changed"
  [ "$(git -C "$repo" rev-parse local)" != "$local_before" ] || fail "local was not rebased"
  git -C "$repo" merge-base --is-ancestor "$tip" local || fail "local lacks the reviewed commit"
  [ -f "$repo/private.conf" ] || fail "local lost the private overlay"
  [ -z "$(git -C "$repo" status --porcelain)" ] || fail "local checkout is dirty"
  "$CHECK" --root "$repo" >/dev/null || fail "installed documentation is invalid"
  pass "local landing accepts a classified addition and updates main and local"
}

assert_landing_refused() {
  local expected=$1 tip main_before local_before out
  tip=$(git -C "$repo" rev-parse fm/docs)
  main_before=$(git -C "$repo" rev-parse main)
  local_before=$(git -C "$repo" rev-parse local)
  if out=$(land_docs "$tip" 2>&1); then
    fail "local landing should have refused: $out"
  fi
  assert_contains "$out" "$expected" "landing did not explain the refusal"
  [ "$(git -C "$repo" rev-parse main)" = "$main_before" ] || fail "main moved"
  [ "$(git -C "$repo" rev-parse local)" = "$local_before" ] || fail "local moved"
  [ "$(git -C "$repo" rev-parse fm/docs)" = "$tip" ] || fail "delivery moved"
  [ -z "$(git -C "$repo" status --porcelain)" ] || fail "project checkout changed"
  [ "$(cat "$fm_home/state/docs.status")" = 'done [at=1]: ready in branch fm/docs' ] || fail "ready record changed"
  [ -f "$fm_home/state/docs.meta" ] || fail "landing discarded the delivery record"
}

test_unclassified_delivery_keeps_all_refs() {
  local repo fm_home
  make_landing_repo unclassified
  mkdir -p "$fm_home/config/restart"
  printf "restart=touch '%s/restarted'\nverify=true\n" "$fm_home" > "$fm_home/config/restart/project"
  printf '# Unclassified\n' > "$repo/docs/unclassified.md"
  git -C "$repo" add docs
  git -C "$repo" commit -qm 'Add unclassified guide'
  run_expect_failure 'unclassified: docs/unclassified.md' "$CHECK" --root "$repo"
  git -C "$repo" checkout -q main
  "$CHECK" --root "$repo" >/dev/null || fail "baseline documentation is invalid"
  assert_landing_refused 'unclassified: docs/unclassified.md'
  [ ! -e "$fm_home/restarted" ] || fail "rejected documentation restarted the service"
  [ ! -e "$fm_home/state/.post-install-continuations" ] || fail "rejection staged an installation receipt"
  pass "local landing refuses an unclassified addition and preserves all three refs and the delivery"
}

test_link_breaks_only_after_rebase() {
  local repo fm_home
  make_landing_repo "$1"
  printf '\n[Example](example.dat)\n' >> "$repo/README.md"
  git -C "$repo" add README.md
  git -C "$repo" commit -qm 'Link the existing example'
  "$CHECK" --root "$repo" >/dev/null || fail "the delivery itself has invalid documentation"
  git -C "$repo" checkout -q "$2"
  git -C "$repo" rm -q example.dat
  git -C "$repo" commit -qm 'Remove the unused example'
  "$CHECK" --root "$repo" >/dev/null || fail "the destination itself has invalid documentation"
  if [ "$2" = local ]; then
    # A hook-generated file cannot satisfy a link in a committed tree.
    export DOC_HOOK_CALLED="$TMP_ROOT/$1/rewrite-called"
    cat > "$repo/.git/hooks/post-rewrite" <<'SH'
#!/usr/bin/env bash
printf 'generated\n' > example.dat
touch "$DOC_HOOK_CALLED"
SH
    chmod +x "$repo/.git/hooks/post-rewrite"
  fi
  assert_landing_refused 'unresolved local link in README.md: example.dat'
  if [ "$2" = local ]; then
    [ -f "$DOC_HOOK_CALLED" ] || fail "overlay rebase did not run its post-rewrite hook"
    unset DOC_HOOK_CALLED
  fi
  pass "local landing checks the composed documentation after rebasing onto $2"
}

test_firstmate_overlay_honors_pre_rebase_hook() (
  local repo fm_home tip
  make_landing_repo overlay-hook
  printf '\nDelivery prose.\n' >> "$repo/docs/evidence.md"
  git -C "$repo" commit -qam 'Update classified evidence'
  tip=$(git -C "$repo" rev-parse HEAD)
  git -C "$repo" checkout -q local
  printf 'private\n' > "$repo/private.conf"
  git -C "$repo" add private.conf
  git -C "$repo" commit -qm 'Private overlay'
  git -C "$repo" config core.hooksPath .git/policy-hooks
  mkdir "$repo/.git/policy-hooks"
  export DOC_EXPECTED_UPSTREAM="$tip"
  cat > "$repo/.git/policy-hooks/pre-rebase" <<'SH'
#!/usr/bin/env bash
set -eu
[ "$1" = main ] && [ "$(git rev-parse "$1")" = "$DOC_EXPECTED_UPSTREAM" ] &&
  [ "$(git symbolic-ref --short HEAD)" = local ] || { echo 'unexpected overlay rebase context' >&2; exit 1; }
if [ ! -f "$(dirname "$0")/allow" ]; then
  echo 'local overlay pre-rebase policy refused' >&2
  exit 1
fi
SH
  chmod +x "$repo/.git/policy-hooks/pre-rebase"
  assert_landing_refused 'local overlay pre-rebase policy refused'
  touch "$repo/.git/policy-hooks/allow"
  local out
  out=$(land_docs "$tip" 2>&1) || fail "allowed overlay rebase failed: $out"
  [ "$(git -C "$repo" rev-parse main)" = "$tip" ] || fail "main did not land the reviewed commit"
  git -C "$repo" merge-base --is-ancestor "$tip" local || fail "local lacks the reviewed commit"
  [ -f "$repo/private.conf" ] || fail "local lost the private overlay"
  "$CHECK" --root "$repo" >/dev/null || fail "installed documentation is invalid"
  pass "local landing honors Firstmate's overlay pre-rebase hook before moving refs"
)

test_service_retry_checks_overlay_on_current_main() (
  local repo fm_home tip newest receipt out
  make_landing_repo service-retry
  printf '\nDelivery prose.\n' >> "$repo/docs/evidence.md"
  git -C "$repo" commit -qam 'Update classified evidence'
  tip=$(git -C "$repo" rev-parse HEAD)
  git -C "$repo" checkout -q local
  mkdir -p "$fm_home/config/restart"
  printf "restart=touch '%s/restarted'\nverify=test -f '%s/responds'\n" "$fm_home" "$fm_home" > "$fm_home/config/restart/project"
  export FM_RESTART_VERIFY_TRIES=1
  out=$(land_docs "$tip" 2>&1) || fail "first landing failed: $out"
  assert_contains "$out" 'did not answer its verify command' "service verification did not fail"
  receipt="$fm_home/state/.post-install-continuations/docs-$tip"
  [ "$(cat "$receipt.unverified")" = "docs $tip" ] || fail "first landing lost its service receipt"
  [ ! -e "$receipt.pending" ] || fail "unverified service produced a continuation"

  git -C "$repo" rm -q example.dat
  git -C "$repo" commit -qm 'Remove the unused example'
  git -C "$repo" checkout -q main
  printf '\n[Example](example.dat)\n' >> "$repo/README.md"
  git -C "$repo" commit -qam 'Link the existing example'
  newest=$(git -C "$repo" rev-parse main)
  git -C "$repo" checkout -q local
  rm -f -- "$fm_home/restarted"
  touch "$fm_home/responds"
  assert_landing_refused 'unresolved local link in README.md: example.dat'
  [ ! -e "$fm_home/restarted" ] || fail "rejected overlay restarted the service"
  [ "$(cat "$receipt.unverified")" = "docs $tip" ] && [ ! -e "$receipt.pending" ] ||
    fail "rejected overlay changed the original receipt"

  git -C "$repo" revert --no-edit HEAD >/dev/null || fail "could not repair the local overlay"
  out=$(land_docs "$tip" 2>&1) || fail "retry with valid overlay failed: $out"
  assert_contains "$out" 'verified project responds' "retry did not verify the original landing"
  [ "$(git -C "$repo" rev-parse main)" = "$newest" ] || fail "service retry moved main"
  [ "$(git -C "$repo" rev-parse fm/docs)" = "$tip" ] || fail "service retry moved the delivery"
  git -C "$repo" merge-base --is-ancestor "$newest" local || fail "service retry used the old upstream"
  [ "$(cat "$receipt.pending")" = "docs $tip" ] && [ ! -e "$receipt.unverified" ] ||
    fail "successful retry did not promote the original receipt"
  pass "local service retry validates the overlay on current main and keeps the original receipt"
)

# An operator can move local while a landing records its delivery. The landing
# then rebases what is installed instead of restoring the tip it prepared.
test_late_landing_keeps_a_concurrent_local_move() (
  local repo fm_home tip later out
  make_landing_repo concurrent
  printf '# New guide\n' > "$repo/docs/guide.md"
  jq '.surfaces += [{"path":"docs/guide.md","audience":"operator-current"}]' \
    "$repo/docs/documentation-audiences.json" > "$repo/inventory.tmp" || fail "could not classify the guide"
  mv "$repo/inventory.tmp" "$repo/docs/documentation-audiences.json"
  git -C "$repo" add docs
  git -C "$repo" commit -qm 'Add classified guide'
  tip=$(git -C "$repo" rev-parse HEAD)
  git -C "$repo" checkout -q local
  # Right after main lands, an operator integrates a later commit and installs it.
  mkdir -p "$repo/.git/hooks"
  cat > "$repo/.git/hooks/reference-transaction" <<'SH'
#!/usr/bin/env bash
[ "$1" = committed ] && [ ! -e "$LATE_MARK" ] || exit 0
[ "$(git rev-parse --absolute-git-dir)" = "$LATE_GIT_DIR" ] || exit 0
grep -q ' refs/heads/main$' || exit 0
touch "$LATE_MARK"
later=$(git commit-tree "$(git rev-parse 'main^{tree}')" -p main -m later) || exit 1
git update-ref refs/heads/main "$later" || exit 1
git reset -q --keep "$later" || exit 1
printf '%s\n' "$later" > "$LATE_MARK"
SH
  chmod +x "$repo/.git/hooks/reference-transaction"
  export LATE_MARK="$TMP_ROOT/concurrent/late" LATE_GIT_DIR
  LATE_GIT_DIR=$(git -C "$repo" rev-parse --absolute-git-dir)
  out=$(land_docs "$tip" 2>&1) || fail "delivery refused: $out"
  later=$(cat "$LATE_MARK" 2>/dev/null)
  [ -n "$later" ] || fail "the concurrent move did not run: $out"
  [ "$(git -C "$repo" rev-parse main)" = "$later" ] || fail "main lost the concurrent commit"
  [ "$(git -C "$repo" rev-parse local)" = "$later" ] \
    || fail "the landing put back an older local: $(git -C "$repo" log --oneline -3 local)"
  [ -z "$(git -C "$repo" status --porcelain)" ] || fail "local checkout is dirty"
  pass "a late landing keeps a local the operator moved while it recorded the delivery"
)

test_repository_inventory_passes
test_duplicate_and_setup_classification_fail
test_required_pointer_fails
test_local_links_and_no_keyword_heuristic
test_classified_delivery_lands_on_main_and_local
test_unclassified_delivery_keeps_all_refs
test_link_breaks_only_after_rebase delivery-rebase main
test_link_breaks_only_after_rebase overlay-rebase local
test_firstmate_overlay_honors_pre_rebase_hook
test_service_retry_checks_overlay_on_current_main
test_late_landing_keeps_a_concurrent_local_move
