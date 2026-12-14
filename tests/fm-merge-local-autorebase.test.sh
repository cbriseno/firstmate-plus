#!/usr/bin/env bash
# Behavior tests for bin/fm-merge-local.sh landing a branch that fell behind the
# default: it rebases and lands without running the publication batch, or
# refuses with the exact cause and changes no ref.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

MERGE_LOCAL="$ROOT/bin/fm-merge-local.sh"
TMP_ROOT=$(fm_test_tmproot fm-merge-local-autorebase)

# Project on main with a stub bin/fm-test-run.sh that records any invocation.
# The ship branch adds <ship file> and main then advances by one commit
# touching <main file> (conflicting when equal).
make_case() {  # <name> <main-file> <ship-file>
  local dir="$TMP_ROOT/$1"
  HOME_DIR="$dir/home"
  PROJ="$dir/projects/svc"
  ID="$1-t1"
  mkdir -p "$HOME_DIR/data" "$HOME_DIR/state" "$HOME_DIR/config" "$PROJ/bin"
  git -C "$PROJ" init -q -b main
  git -C "$PROJ" config user.name Test
  git -C "$PROJ" config user.email test@example.invalid
  printf 'base\n' > "$PROJ/shared"
  printf '#!/usr/bin/env bash\necho "$*" > "%s/ran"\n' "$dir" > "$PROJ/bin/fm-test-run.sh"
  chmod +x "$PROJ/bin/fm-test-run.sh"
  git -C "$PROJ" add -A
  git -C "$PROJ" commit -qm base
  git -C "$PROJ" checkout -qb "fm/$ID"
  printf 'ship\n' > "$PROJ/$3"
  git -C "$PROJ" add -A
  git -C "$PROJ" commit -qm ship
  git -C "$PROJ" checkout -q main
  printf 'other\n' > "$PROJ/$2"
  git -C "$PROJ" add -A
  git -C "$PROJ" commit -qm other
  printf 'project=%s\nmode=local-only\nbranch=fm/%s\n' "$PROJ" "$ID" > "$HOME_DIR/state/$ID.meta"
}

land() {
  STATUS=0
  OUT=$(FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    "$MERGE_LOCAL" "$@" "$ID" 2>&1) || STATUS=$?
}

test_clean_rebase_lands_without_publication_batch() {
  make_case clean other ship
  local main_before; main_before=$(git -C "$PROJ" rev-parse main)
  land --expect-head "$(git -C "$PROJ" rev-parse "fm/$ID")"
  [ "$STATUS" -eq 0 ] || fail "a behind but non-conflicting branch did not land: $OUT"
  [ -f "$PROJ/ship" ] && [ -f "$PROJ/other" ] || fail "main lacks the rebased work"
  git -C "$PROJ" merge-base --is-ancestor "$main_before" main || fail "published main history was rewritten"
  [ "$(git -C "$PROJ" rev-parse main)" = "$(git -C "$PROJ" rev-parse "fm/$ID")" ] || fail "ship branch is not the landed head"
  [ ! -e "$TMP_ROOT/clean/ran" ] || fail "local integration ran the publication battery: $(cat "$TMP_ROOT/clean/ran")"
  pass "fm-merge-local: a behind branch rebases and lands without running the publication batch"
}

test_pre_rebase_hook_gates_diverged_delivery() (
  local scope=$1 hooks main_before worker_before local_before ready meta
  make_case "pre-rebase-$scope" other ship
  if [ "$scope" = project ]; then
    hooks="$PROJ/.git/policy-hooks"
    git -C "$PROJ" config --local core.hooksPath .git/policy-hooks
  else
    hooks="$TMP_ROOT/pre-rebase-$scope/hooks"
    export GIT_CONFIG_GLOBAL="$TMP_ROOT/pre-rebase-$scope/gitconfig"
    git config --global core.hooksPath "$hooks"
  fi
  mkdir "$hooks"
  cat > "$hooks/pre-rebase" <<'SH'
#!/usr/bin/env bash
set -eu
hook_dir=$(dirname "$0")
printf '%s\n' "$1" >> "$hook_dir/calls"
if [ ! -f "$hook_dir/allow" ]; then
  echo 'pre-rebase policy refused the delivery' >&2
  exit 1
fi
SH
  chmod +x "$hooks/pre-rebase"
  git -C "$PROJ" branch local || fail "could not create the local ref"
  main_before=$(git -C "$PROJ" rev-parse main)
  worker_before=$(git -C "$PROJ" rev-parse "fm/$ID")
  local_before=$(git -C "$PROJ" rev-parse local)
  ready="done [at=1]: ready in branch fm/$ID"
  printf '%s\n' "$ready" > "$HOME_DIR/state/$ID.status"
  meta=$(cat "$HOME_DIR/state/$ID.meta")

  land --expect-head "$worker_before"
  [ "$STATUS" -eq 1 ] || fail "landing ignored the $scope pre-rebase veto: $STATUS $OUT"
  assert_contains "$OUT" 'pre-rebase policy refused the delivery' "hook veto diagnostics were lost"
  [ -f "$hooks/calls" ] && [ "$(cat "$hooks/calls")" = "$main_before" ] || fail "hook did not see the expected upstream"
  [ "$(git -C "$PROJ" rev-parse main)" = "$main_before" ] || fail "main moved after the hook veto"
  [ "$(git -C "$PROJ" rev-parse local)" = "$local_before" ] || fail "local moved after the hook veto"
  [ "$(git -C "$PROJ" rev-parse "fm/$ID")" = "$worker_before" ] || fail "delivery moved after the hook veto"
  [ "$(cat "$HOME_DIR/state/$ID.status")" = "$ready" ] || fail "ready record changed after the hook veto"
  [ "$(cat "$HOME_DIR/state/$ID.meta")" = "$meta" ] || fail "delivery record changed after the hook veto"
  [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail "project checkout changed after the hook veto"

  touch "$hooks/allow"
  land --expect-head "$worker_before"
  [ "$STATUS" -eq 0 ] || fail "landing refused after the hook allowed rebase: $STATUS $OUT"
  [ "$(cat "$hooks/calls")" = "$(printf '%s\n%s' "$main_before" "$main_before")" ] || fail "permitted rebase did not run the hook exactly once"
  [ "$(git -C "$PROJ" rev-parse main)" = "$(git -C "$PROJ" rev-parse "fm/$ID")" ] || fail "permitted delivery did not land"
  [ -f "$PROJ/ship" ] && [ -f "$PROJ/other" ] || fail "permitted rebase lost delivered content"
  pass "fm-merge-local: $scope pre-rebase hook preserves refs and delivery on veto, and allows landing on permission"
)

test_changed_delivery_refuses() {
  make_case changed other ship
  local main_before worker_before
  main_before=$(git -C "$PROJ" rev-parse main)
  worker_before=$(git -C "$PROJ" rev-parse "fm/$ID")
  land --expect-head "$main_before"
  [ "$STATUS" -eq 1 ] || fail "unexpected result for changed delivery: $STATUS $OUT"
  assert_contains "$OUT" "review the new delivery" "missing changed delivery reason"
  [ "$(git -C "$PROJ" rev-parse main)" = "$main_before" ] || fail "main moved"
  [ "$(git -C "$PROJ" rev-parse "fm/$ID")" = "$worker_before" ] || fail "worker branch moved"
  pass "fm-merge-local: a different delivery requires fresh review before either branch moves"
}

test_conflict_refuses_with_exact_cause_and_changes_nothing() {
  make_case conflict shared shared
  local m b; m=$(git -C "$PROJ" rev-parse main); b=$(git -C "$PROJ" rev-parse "fm/$ID")
  land
  [ "$STATUS" -eq 1 ] || fail "conflict did not refuse: $STATUS $OUT"
  assert_contains "$OUT" "conflicts in: shared" "the conflicting file was not named"
  [ "$(git -C "$PROJ" rev-parse main)" = "$m" ] && [ "$(git -C "$PROJ" rev-parse "fm/$ID")" = "$b" ] || fail "a ref moved on conflict"
  [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail "project tree was touched"
  pass "fm-merge-local: a conflicting rebase refuses naming the file and moves nothing"
}

test_published_branch_is_not_rewritten() {
  make_case published other ship
  git -C "$PROJ" update-ref refs/remotes/origin/fm/"$ID" "fm/$ID"
  local b; b=$(git -C "$PROJ" rev-parse "fm/$ID")
  land
  [ "$STATUS" -eq 1 ] || fail "published branch was rebased: $STATUS $OUT"
  [ "$(git -C "$PROJ" rev-parse "fm/$ID")" = "$b" ] || fail "published branch moved"
  pass "fm-merge-local: a branch already on a remote is never rewritten"
}

test_worker_copy_stays_clean_after_rebase_landing() {
  make_case copy other ship
  local wt="$TMP_ROOT/copy/worker"
  git -C "$PROJ" worktree add -q "$wt" "fm/$ID" || fail "could not create the worker copy"
  printf 'scratch\n' > "$wt/untracked-note"
  land
  [ "$STATUS" -eq 0 ] || fail "a behind branch did not land: $OUT"
  [ "$(git -C "$wt" rev-parse HEAD)" = "$(git -C "$PROJ" rev-parse main)" ] || fail "worker copy is not at the landed head"
  [ -z "$(git -C "$wt" status --porcelain --untracked-files=no)" ] || fail "worker copy shows the landed commits as changes: $(git -C "$wt" status --porcelain)"
  [ -f "$wt/other" ] || fail "worker copy lacks main's new files"
  [ -f "$wt/untracked-note" ] || fail "worker copy lost its own untracked file"
  pass "fm-merge-local: the worker copy follows the rebased branch and stays clean"
}

test_worker_copy_keeps_its_own_edits_after_rebase_landing() {
  make_case copyedit other ship
  local wt="$TMP_ROOT/copyedit/worker"
  git -C "$PROJ" worktree add -q "$wt" "fm/$ID" || fail "could not create the worker copy"
  printf 'edited\n' > "$wt/ship"
  land
  [ "$STATUS" -eq 0 ] || fail "a behind branch did not land: $OUT"
  [ "$(cat "$wt/ship")" = edited ] || fail "worker copy lost its uncommitted edit"
  [ "$(git -C "$wt" status --porcelain --untracked-files=no)" = " M ship" ] || fail "worker copy shows more than its own edit: $(git -C "$wt" status --porcelain)"
  pass "fm-merge-local: a worker copy with its own uncommitted edit keeps only that edit"
}

test_clean_rebase_lands_without_publication_batch
test_pre_rebase_hook_gates_diverged_delivery global
test_pre_rebase_hook_gates_diverged_delivery project
test_changed_delivery_refuses
test_worker_copy_stays_clean_after_rebase_landing
test_worker_copy_keeps_its_own_edits_after_rebase_landing
test_conflict_refuses_with_exact_cause_and_changes_nothing
test_published_branch_is_not_rewritten

test_remote_ready_line_lands_and_syncs() {
  local dir="$TMP_ROOT/remote" primary="$TMP_ROOT/remote/primary" remote="$TMP_ROOT/remote/home"
  local host_root="$TMP_ROOT/remote/host's checkout" fake="$TMP_ROOT/remote/ssh" remote_tip primary_tip
  mkdir -p "$primary/bin" "$primary/data" "$primary/state" "$primary/config"
  git -C "$primary" init -q -b main || fail "could not create primary"
  git -C "$primary" config user.name Test
  git -C "$primary" config user.email test@example.invalid
  printf 'data/\nstate/\nconfig/\n.fm-secondmate-*\n' > "$primary/.gitignore"
  printf '# Firstmate\n' > "$primary/AGENTS.md"
  cp "$ROOT/bin/fm-remote-file.sh" "$ROOT/bin/fm-captain-hold.sh" "$ROOT/bin/fm-remote-secondmate-control.sh" "$primary/bin/"
  cp "$ROOT/bin/fm-ff-lib.sh" "$ROOT/bin/fm-secondmate-registry-lib.sh" "$primary/bin/"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$primary/bin/fm-guard.sh"
  chmod +x "$primary/bin/fm-guard.sh"
  git -C "$primary" add -A
  git -C "$primary" commit -qm base
  git clone -q --no-hardlinks "$primary" "$remote" || fail "could not create remote home"
  git clone -q --no-hardlinks "$primary" "$host_root" || fail "could not create remote code root"
  git -C "$remote" config user.name Test
  git -C "$remote" config user.email test@example.invalid
  git -C "$remote" checkout -qb fm/return-task
  printf 'from the remote\n' > "$remote/delivered"
  git -C "$remote" add delivered
  git -C "$remote" commit -qm 'Remote delivery'
  remote_tip=$(git -C "$remote" rev-parse HEAD)
  git -C "$remote" checkout -q main
  git -C "$primary" commit -qm 'Primary advanced while worker ran' --allow-empty
  primary_tip=$(git -C "$primary" rev-parse HEAD)
  mkdir -p "$remote/state" "$remote/data"
  printf 'mobile\n' > "$remote/.fm-secondmate-home"
  printf 'kind=ship\nmode=local-only\nproject=%s\nbranch=fm/return-task\n' "$remote" > "$remote/state/return-task.meta"
  printf 'done [at=1]: ready in branch fm/return-task at %s. Checks passed.\n' "$remote_tip" > "$remote/state/return-task.status"
  printf '%s\n' "- mobile - remote route (host: remote-mac; root: $host_root; home: $remote; scope: delivery; projects: none; added 2026-11-24)" > "$primary/data/secondmates.md"
  printf 'kind=secondmate\nbackend=remote\nwindow=remote:mobile\nendpoint_task_id=mobile\nhome=%s\nremote_host=remote-mac\nremote_root=%s\n' \
    "$remote" "$host_root" > "$primary/state/mobile.meta"
  printf '\n- firstmate [local-only] - project\n' > "$primary/data/projects.md"
  printf 'done [key=child-outcome-return-task-done-aabbccdd] [at=2]: child return-task done: ready in branch fm/return-task at %s. Checks passed. mode=local-only yolo=off head=%s report=data/remote-secondmates/mobile/data/return-task/report.md\n' \
    "$remote_tip" "$remote_tip" > "$primary/state/mobile.status"
  cat > "$fake" <<'SH'
#!/usr/bin/env bash
set -eu
while [ "${1:-}" = -o ]; do shift 2; done
[ "${1:-}" != -- ] || shift
[ "$1" = remote-mac ] || exit 91
printf 'contact\n' >> "$LAND_CONTACT"
shift
case "$1" in
  'git-upload-pack '*) [ ! -f "$LAND_REJECT_FETCH" ] || { printf 'private-transport-sentinel\n' >&2; exit 255; }; exec bash -c "$1" ;;
  'git-receive-pack '*|'bash -s -- '*) exec bash -c "$1" ;;
  fm-remote-entrypoint.sh) ;;
  *) exit 92 ;;
esac
decode_argv() {
  printf '%s' "$1" | base64 --decode 2>/dev/null || printf '%s' "$1" | base64 -D
}
args=()
while IFS= read -r -d '' arg; do args+=("$arg"); done < <(decode_argv "$5")
case "${args[0]}:${args[1]}" in
  fm-remote-file.sh:get)
    if [ "${args[2]}" = state/return-task.meta ] && [ -f "$LAND_REJECT_META" ]; then
      printf 'private-transport-sentinel\n' >&2; exit 255
    fi ;;
  fm-remote-secondmate-control.sh:send)
    printf '%s\n' "${args[3]}" >> "$LAND_SEND"
    exit 0 ;;
  fm-remote-secondmate-control.sh:sync)
    [ ! -f "$LAND_REJECT_SYNC" ] || exit 255 ;;
esac
FM_HOME="$LAND_REMOTE" FM_ROOT_OVERRIDE="$LAND_HOST_ROOT" exec "$LAND_TOOLS/bin/${args[0]}" "${args[@]:1}"
SH
  chmod +x "$fake"
  (
    export FM_HOME="$primary" FM_ROOT_OVERRIDE="$primary" FM_SSH_BIN="$fake" FM_SEND_REMOTE_BUDGET=120
    export LAND_TOOLS="$ROOT" LAND_REMOTE="$remote" LAND_HOST_ROOT="$host_root"
    export LAND_SEND="$dir/delivered-message" LAND_REJECT_SYNC="$dir/reject-sync"
    export LAND_CONTACT="$dir/contact"
    export LAND_REJECT_FETCH="$dir/reject-fetch" LAND_REJECT_META="$dir/reject-meta" FM_OBLIGATION_SECONDS=1
    # An existing installation has acknowledged this revision in its home,
    # although its transport still executes from an older root checkout.
    git -C "$host_root" fetch -q "$primary" "$primary_tip:refs/fm/primary-main"
    git -C "$remote" fetch -q "$host_root" "$primary_tip"
    git -C "$remote" merge -q --ff-only "$primary_tip"
    printf '%s\n' "$primary_tip" > "$primary/state/.remote-main-mobile"
    printf '# Uncommitted work\n' >> "$host_root/AGENTS.md"
    if "$ROOT/bin/fm-remote-land.sh" --sync; then
      fail "a dirty code root was reported as synchronized"
    fi
    assert_grep '# Uncommitted work' "$host_root/AGENTS.md" "the root's edit was overwritten"
    [ "$(< "$primary/state/.remote-main-mobile")" = "$primary_tip" ] || fail "the incomplete sync was acknowledged"
    git -C "$host_root" checkout -q -- AGENTS.md
    "$ROOT/bin/fm-remote-land.sh" --tick 2>&1 || true
    [ "$(git -C "$primary" rev-parse main)" = "$primary_tip" ] || fail "yolo off allowed automatic integration"
    [ "$(git -C "$host_root" rev-parse HEAD)" = "$primary_tip" ] || fail "the code root stayed behind an already synced home"
    printf '\n- firstmate [local-only +yolo] - project\n' > "$primary/data/projects.md"
    local explicit_out explicit_rc
    explicit_rc=0
    explicit_out=$("$ROOT/bin/fm-remote-land.sh" mobile '../invalid' 2>&1) || explicit_rc=$?
    [ "$explicit_rc" -eq 2 ] || fail 'invalid task id was accepted'
    assert_contains "$explicit_out" 'valid task id' 'invalid input rejection was silent'
    explicit_rc=0
    explicit_out=$("$ROOT/bin/fm-remote-land.sh" mobile missing-task 2>&1) || explicit_rc=$?
    [ "$explicit_rc" -ne 0 ] || fail 'missing task was accepted'
    assert_contains "$explicit_out" 'no ready result' 'missing task rejection was silent'

    local ready_status="$dir/ready.status" mirror_note='ready in branch fm/return-task'
    cp "$primary/state/mobile.status" "$ready_status"
    sed 's/ report=/ return=none report=/' "$ready_status" > "$primary/state/mobile.status"
    explicit_rc=0
    explicit_out=$("$ROOT/bin/fm-remote-land.sh" --expect-head "$remote_tip" mobile return-task 2>&1) || explicit_rc=$?
    [ "$explicit_rc" -ne 0 ] || fail 'a reviewed head overrode an explicit return refusal'
    assert_contains "$explicit_out" 'no authorized return' 'the original refusal was masked by the prose'

    local malformed
    for malformed in \
      "$mirror_note Checks passed. head=$remote_tip mode=local-only head=$remote_tip" \
      "$mirror_note Checks passed. mode=local-only head=$remote_tip head=$remote_tip" \
      "$mirror_note Checks passed. mode=local-only head=$remote_tip return=bogus" \
      "$mirror_note Checks passed. mode=local-only head=${remote_tip:0:39}" \
      "$mirror_note ready in branch fm/alternate mode=local-only head=$remote_tip" \
      "$mirror_note at $primary_tip. Checks passed. mode=local-only head=$remote_tip"; do
      printf 'done [key=child-outcome-return-task-done-aabbccdd]: child return-task done: %s\n' "$malformed" \
        > "$primary/state/mobile.status"
      explicit_rc=0
      explicit_out=$("$ROOT/bin/fm-remote-land.sh" mobile return-task 2>&1) || explicit_rc=$?
      [ "$explicit_rc" -ne 0 ] || fail "a malformed result was accepted: $malformed"
      assert_contains "$explicit_out" 'no ready result' "a malformed result reached the landing gate: $malformed"
    done
    cp "$ready_status" "$primary/state/mobile.status"
    [ "$(git -C "$primary" rev-parse main)" = "$primary_tip" ] || fail 'a refused result moved main'

    touch "$LAND_REJECT_META"
    explicit_rc=0
    explicit_out=$("$ROOT/bin/fm-remote-land.sh" mobile return-task 2>&1) || explicit_rc=$?
    [ "$explicit_rc" -ne 0 ] || fail 'unreadable remote metadata was accepted'
    assert_contains "$explicit_out" 'remote task metadata' 'remote read rejection was silent'
    [[ "$explicit_out" != *private-transport-sentinel* ]] || fail 'remote read output leaked'
    rm -f -- "$LAND_REJECT_META"
    touch "$LAND_REJECT_FETCH"
    explicit_rc=0
    explicit_out=$("$ROOT/bin/fm-remote-land.sh" mobile return-task 2>&1) || explicit_rc=$?
    [ "$explicit_rc" -ne 0 ] || fail 'failed fetch was accepted'
    assert_contains "$explicit_out" 'cannot fetch the remote ready branch' 'fetch failure was silent'
    [[ "$explicit_out" != *private-transport-sentinel* ]] || fail 'transport output leaked'
    "$ROOT/bin/fm-remote-land.sh" --tick || fail 'failed fetch stopped the remote scan'
    sleep 2
    "$ROOT/bin/fm-remote-land.sh" --tick || fail 'failed fetch stopped the reminder scan'
    local obligation="$primary/state/.obligation-remote-land-mobile-child-outcome-return-task-done-aabbccdd"
    [ -f "$obligation" ] || fail 'failed remote landing had no obligation on the primary'
    assert_grep 'obligation:remote-land-mobile-child-outcome-return-task-done-aabbccdd' "$primary/state/.wake-queue" 'primary was not reminded about the failed remote landing'
    mkdir -p "$primary/state/.afk"
    "$ROOT/bin/fm-remote-land.sh" --tick || fail 'away scan failed'
    [ ! -e "$obligation" ] || fail 'a remote landing waiting for the captain remained overdue'
    rmdir "$primary/state/.afk"
    rm -f -- "$LAND_REJECT_FETCH"
    touch "$LAND_REJECT_SYNC"
    "$ROOT/bin/fm-remote-land.sh" mobile return-task 2>&1 || true
    [ -f "$primary/delivered" ] || fail "the remote ready branch did not land on primary main"
    [ -f "$LAND_SEND" ] && fail "the official was notified before sync"
    [ "$(git -C "$primary" rev-parse "refs/remotes/mobile/fm/return-task")" = "$remote_tip" ] || fail "the fetched source was rewritten"
    git -C "$primary" merge-base --is-ancestor "$primary_tip" main || fail "primary history was rewritten"
    rm -f -- "$LAND_REJECT_SYNC"
    "$ROOT/bin/fm-remote-land.sh" mobile return-task || fail "explicit landing retry failed"
    [ "$(git -C "$remote" rev-parse main)" = "$(git -C "$primary" rev-parse main)" ] || fail "the remote home did not synchronize on retry"
    [ ! -e "$obligation" ] || fail 'completed remote landing retained its obligation'
    assert_grep 'primary integrated return-task' "$LAND_SEND" "the official did not receive the landing confirmation"
    "$ROOT/bin/fm-remote-land.sh" --tick 2>&1 || true
    [ "$(wc -l < "$LAND_SEND")" -eq 1 ] || fail "the ready line replayed its acknowledgement"

    git -C "$primary" checkout -qb fm/local-followup
    printf 'ordinary local follow-up\n' > "$primary/followup"
    git -C "$primary" add followup
    git -C "$primary" commit -qm 'Ordinary local integration'
    git -C "$primary" checkout -q main
    printf 'project=%s\nmode=local-only\nbranch=fm/local-followup\n' "$primary" > "$primary/state/local-followup.meta"
    # Registered machines still receive integrations when no agent is running.
    mv "$primary/state/mobile.meta" "$dir/stopped-mate.meta"
    "$MERGE_LOCAL" local-followup || fail "ordinary local merge did not land"
    local deadline=$((SECONDS + 180)) landed
    landed=$(git -C "$primary" rev-parse main)
    while { [ "$(git -C "$remote" rev-parse main)" != "$landed" ] ||
            [ "$(git -C "$host_root" rev-parse HEAD)" != "$landed" ]; } && [ "$SECONDS" -lt "$deadline" ]; do
      sleep 0.1
    done
    [ "$(git -C "$remote" rev-parse main)" = "$landed" ] || fail "ordinary local merge did not propagate automatically"
    [ "$(git -C "$host_root" rev-parse HEAD)" = "$landed" ] || fail "remote commands still run from the previous checkout"
    [ "$(git -C "$host_root" rev-parse origin/main)" != "$landed" ] || fail "the private sync moved origin/main"
    [ -f "$remote/state/return-task.status" ] || fail "remote home state was lost"
    rm -f -- "$LAND_CONTACT"
    touch "$primary/config/local-operation"
    "$ROOT/bin/fm-remote-land.sh" --tick || fail "the local-operation tick failed"
    "$ROOT/bin/fm-remote-land.sh" --sync || fail "the local-operation sync request failed"
    local route_rc=0
    "$ROOT/bin/fm-on.sh" mobile fm-remote-file.sh get state/return-task.meta 1024 || route_rc=$?
    [ "$route_rc" -eq 255 ] || fail "an isolated route reported a completed transport"
    [ ! -e "$LAND_CONTACT" ] || fail "local operation contacted a registered transport"
    [ "$(wc -l < "$LAND_SEND")" -eq 1 ] || fail "local operation changed the delivery receipt"
    rm -f -- "$primary/config/local-operation"
    "$ROOT/bin/fm-on.sh" mobile fm-remote-file.sh get state/return-task.meta 1024 >/dev/null ||
      fail "explicit release of local operation did not restore transport"
    [ -s "$LAND_CONTACT" ] || fail "the restored route did not reach the sentinel"

    # The sender and the receiver have independent task state. Close on the
    # sender before making its real terminal receipt visible to the receiver.
    mv "$dir/stopped-mate.meta" "$primary/state/mobile.meta"
    local worker="$dir/worker" closed_tip closed_main before_closed legacy_tip receipt_path
    git -C "$remote" checkout -qb fm/closed-task
    printf 'preserved delivery\n' > "$remote/closed-delivery"
    git -C "$remote" add closed-delivery
    git -C "$remote" commit -qm 'Delivery before closing'
    closed_tip=$(git -C "$remote" rev-parse HEAD)
    git -C "$remote" checkout -q main
    git clone -q --no-hardlinks -b fm/closed-task "$remote" "$worker" || fail "could not create the worker copy"
    git -C "$worker" remote remove origin
    printf 'schema=fm-secondmate-parent.v1\nroute=remote\n' > "$remote/.fm-secondmate-parent"
    mkdir -p "$remote/config" "$dir/close-bin"
    printf '%s\n' manual > "$remote/config/backlog-backend"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/close-bin/tmux"
    cp "$dir/close-bin/tmux" "$dir/close-bin/treehouse"
    cp "$dir/close-bin/tmux" "$dir/close-bin/no-mistakes"
    chmod +x "$dir/close-bin/"*
    {
      printf 'kind=ship\nmode=local-only\nproject=%s\nworktree=%s\n' "$remote" "$worker"
      printf 'branch=fm/closed-task\nwindow=fixture:fm-closed-task\nspawn_gen=closed-task-fixture\n'
    } > "$remote/state/closed-task.meta"
    mkdir -p "$remote/data/closed-task"
    printf '# Checks passed\n' > "$remote/data/closed-task/report.md"
    FM_HOME="$remote" FM_ROOT_OVERRIDE="$remote" \
      bash "$ROOT/bin/fm-task-status.sh" closed-task 'done' "ready in branch fm/closed-task at $closed_tip. Checks passed." \
      || fail "the closed task could not report ready"
    FM_HOME="$remote" FM_ROOT_OVERRIDE="$remote" PATH="$dir/close-bin:$PATH" \
      bash "$ROOT/bin/fm-teardown.sh" closed-task --preserve > "$dir/close.log" 2>&1 \
      || fail "preserving close refused: $(cat "$dir/close.log")"
    [ ! -e "$remote/state/closed-task.meta" ] && [ ! -e "$remote/state/closed-task.status" ] \
      || fail "preserving close left live child state"
    [ "$(git -C "$remote" rev-parse refs/heads/fm/closed-task)" = "$closed_tip" ] \
      || fail "preserving close lost the source branch"
    local capture="$dir/parent-replies.delta" empty_hash
    empty_hash=$(printf '' | shasum -a 256 | awk '{print $1}')
    FM_HOME="$remote" "$ROOT/bin/fm-remote-delta-read.sh" state/parent-replies.status 0 "$empty_hash" 1 > "$capture" \
      || fail "the terminal receipt could not be captured"
    "$ROOT/bin/fm-procevent-remote-reply.sh" ingest mobile "$capture" \
      || fail "the terminal receipt could not reach the primary fixture"
    grep -Eq "at $closed_tip\. Checks passed\. mode=local-only head=$closed_tip return=[0-9a-f]{32} report=data/remote-secondmates/mobile/data/closed-task/report\.md$" \
      "$primary/state/mobile.status" || fail "the mirrored delivery lost its prose, scoped head or report"
    "$ROOT/bin/fm-procevent-remote-reply.sh" ingest mobile "$capture" || fail 'the captured delta could not replay'
    [ "$(grep -c 'child closed-task done:' "$primary/state/mobile.status")" -eq 1 ] || fail 'the captured delta replayed the outcome'
    before_closed=$(git -C "$primary" rev-parse main)
    receipt_path="$primary/state/mobile.status"
    cp "$receipt_path" "$dir/closed-status"

    printf '\n- firstmate [local-only] - project\n' > "$primary/data/projects.md"
    if "$ROOT/bin/fm-remote-land.sh" mobile closed-task; then
      fail "an unreviewed delivery landed with automatic integration disabled"
    fi
    if "$ROOT/bin/fm-remote-land.sh" --expect-head "$before_closed" mobile closed-task; then
      fail "approval for another commit allowed landing"
    fi
    git -C "$remote" branch fm/alternate "$closed_tip"
    sed 's@ready in branch fm/closed-task @ready in branch fm/alternate @' "$dir/closed-status" > "$receipt_path"
    if "$ROOT/bin/fm-remote-land.sh" --expect-head "$closed_tip" mobile closed-task; then
      fail "a different branch carrying the same commit replaced the closed delivery"
    fi
    cp "$dir/closed-status" "$receipt_path"
    git -C "$remote" update-ref refs/heads/fm/closed-task "$before_closed" "$closed_tip"
    if "$ROOT/bin/fm-remote-land.sh" --expect-head "$closed_tip" mobile closed-task; then
      fail "a changed branch tip bypassed review"
    fi
    [ "$(git -C "$primary" rev-parse main)" = "$before_closed" ] || fail "a refused delivery changed main"
    if git -C "$primary" show-ref --verify --quiet refs/remotes/mobile/fm/closed-task; then
      fail "an incongruent head replaced the returned ref"
    fi
    [ "$(git -C "$remote" rev-parse refs/heads/fm/closed-task)" = "$before_closed" ] &&
      [ "$(git -C "$remote" rev-parse refs/heads/fm/alternate)" = "$closed_tip" ] \
      || fail "a refusal changed the sender's branches"
    git -C "$remote" update-ref refs/heads/fm/closed-task "$closed_tip" "$before_closed"
    printf '\n- firstmate [local-only +yolo] - project\n' > "$primary/data/projects.md"

    "$ROOT/bin/fm-remote-land.sh" mobile closed-task || fail "approved return could not land after preserving close"
    [ "$(git -C "$primary" rev-parse main)" = "$closed_tip" ] || fail "wrong closed delivery landed"
    closed_main=$(git -C "$primary" rev-parse main)
    "$ROOT/bin/fm-remote-land.sh" mobile closed-task || fail "the closed delivery could not be retried"
    [ "$(git -C "$primary" rev-parse main)" = "$closed_main" ] || fail "a retry changed main"
    [ "$(grep -c 'primary integrated closed-task' "$LAND_SEND")" -eq 1 ] \
      || fail "the closed delivery did not acknowledge exactly once"

    # The pre-upgrade receipt has an exact branch and head but no scope proof.
    git -C "$remote" checkout -qb fm/legacy-task
    printf 'pre-upgrade delivery\n' > "$remote/legacy-delivery"
    git -C "$remote" add legacy-delivery
    git -C "$remote" commit -qm 'Delivery from the previous format'
    legacy_tip=$(git -C "$remote" rev-parse HEAD)
    git -C "$remote" checkout -q main
    printf 'done [key=child-outcome-legacy-task-done-0123abcd] [at=3]: child legacy-task done: ready in branch fm/legacy-task mode=local-only yolo=on head=%s\n' \
      "$legacy_tip" >> "$receipt_path"
    if "$ROOT/bin/fm-remote-land.sh" mobile legacy-task; then
      fail "the closed legacy receipt allowed automatic integration"
    fi
    [ "$(git -C "$primary" rev-parse main)" = "$closed_main" ] || fail "the unreviewed legacy delivery moved main"
    printf '\n- firstmate [local-only] - project\n' > "$primary/data/projects.md"
    "$ROOT/bin/fm-remote-land.sh" --expect-head "$legacy_tip" mobile legacy-task \
      || fail "a reviewed pre-upgrade delivery could not land"
    [ "$(git -C "$primary" rev-parse main)" = "$legacy_tip" ] || fail "the legacy delivery landed a different head"
  ) || exit 1
  pass "a mirrored remote ready line returns and rebases its branch, retries sync and confirms once"
}

test_remote_ready_line_lands_and_syncs

# The checked-out resolution uses the real session ownership check. The
# advisory watcher guard is independent of applying the reviewed Git objects.
apply_overlay_command() {
  local command_root="$HOME_DIR/command" mode=$1
  shift
  mkdir -p "$command_root/bin"
  if [ ! -x "$command_root/bin/fm-guard.sh" ]; then
    printf '#!/bin/sh\nexit 0\n' > "$command_root/bin/fm-guard.sh"
    chmod +x "$command_root/bin/fm-guard.sh"
    ln -s "$(command -v bash)" "$command_root/bin/codex"
  fi
  set -- "$MERGE_LOCAL" --apply-overlay-resolution "$PROJ" "$@"
  if [ "$mode" = primary ]; then
    # shellcheck disable=SC2016 # The named harness expands its own session PID.
    set -- "$command_root/bin/codex" -c '
      printf "%s\n" "$$" > "$FM_STATE_OVERRIDE/.lock"
      "$@"
      exit "$?"
    ' codex "$@"
  fi
  FM_HOME="$HOME_DIR" FM_DATA_OVERRIDE="$HOME_DIR/data" FM_STATE_OVERRIDE="$HOME_DIR/state" \
    FM_CONFIG_OVERRIDE="$HOME_DIR/config" FM_ROOT_OVERRIDE="$command_root" "$@"
}

# The incident's three heads are represented by independent fixture commits:
# local contains an intermediate change that conflicts during rebase, main
# already contains the final version, and the reviewed tree keeps all local
# content plus the four landed planning files.
test_prepared_overlay_resolution() (
  make_case overlay planning-1 shared
  local bundle="$TMP_ROOT/overlay/overlay.bundle" original default prepared wrong rc out plan digest
  git -C "$PROJ" checkout -qb local main^
  printf 'intermediate\n' > "$PROJ/shared"
  git -C "$PROJ" commit -qam intermediate
  printf 'final\n' > "$PROJ/shared"
  printf 'installed only\n' > "$PROJ/installed"
  git -C "$PROJ" add -A
  git -C "$PROJ" commit -qm installed
  original=$(git -C "$PROJ" rev-parse local)
  git -C "$PROJ" checkout -q "fm/$ID"
  printf 'final\n' > "$PROJ/shared"
  for plan in 2 3 4; do
    printf 'planning %s\n' "$plan" > "$PROJ/planning-$plan"
  done
  git -C "$PROJ" add -A
  git -C "$PROJ" commit -qm landing
  git -C "$PROJ" checkout -q local
  land
  [ "$STATUS" -eq 3 ] || fail "expected default landing followed by an overlay conflict: $STATUS $OUT"
  assert_contains "$OUT" 'conflicted and was aborted' 'missing overlay conflict evidence'
  default=$(git -C "$PROJ" rev-parse main)
  [ "$(git -C "$PROJ" rev-parse local)" = "$original" ] || fail "the failed rebase moved local"

  git -C "$PROJ" checkout -qb overlay main
  git -C "$PROJ" checkout "$original" -- installed
  git -C "$PROJ" commit -qm prepared
  prepared=$(git -C "$PROJ" rev-parse HEAD)
  # Distinct advertised commit which drops the local-only file.
  git -C "$PROJ" rm -q installed
  git -C "$PROJ" commit -qm incomplete
  git -C "$PROJ" branch incomplete
  wrong=$(git -C "$PROJ" rev-parse HEAD)
  git -C "$PROJ" reset -q --hard "$prepared"
  git -C "$PROJ" bundle create "$bundle" overlay incomplete "^$default"
  git -C "$PROJ" checkout -q local
  git -C "$PROJ" branch -D overlay incomplete >/dev/null
  printf '%s\n' '- svc [local-only]' > "$HOME_DIR/data/projects.md"

  apply_overlay() {
    rc=0
    out=$(apply_overlay_command "${5:-primary}" "$1" "$2" "$3" "$bundle" "$4" 2>&1) || rc=$?
  }
  apply_overlay "$original" "$default" "$prepared" refs/heads/overlay unowned
  [ "$rc" -eq 1 ] || fail "application without primary ownership did not refuse: $out"
  assert_contains "$out" 'primary' 'missing primary ownership refusal'

  apply_overlay "$default" "$default" "$prepared" refs/heads/overlay
  [ "$rc" -eq 1 ] || fail "stale installed head should refuse: $out"
  assert_contains "$out" 'refs/heads/local does not match' 'missing stale installed head refusal'
  apply_overlay "$original" "$original" "$prepared" refs/heads/overlay
  [ "$rc" -eq 1 ] || fail "stale default head should refuse: $out"
  assert_contains "$out" 'refs/heads/main does not match' 'missing stale default head refusal'
  apply_overlay "$original" "$default" "$wrong" refs/heads/overlay
  [ "$rc" -eq 1 ] || fail "mismatched bundle head should refuse: $out"
  assert_contains "$out" 'does not advertise the exact reviewed commit' 'missing bundle mismatch refusal'
  apply_overlay "$original" "$default" "$wrong" refs/heads/incomplete
  [ "$rc" -eq 1 ] || fail "lost installed content should refuse: $out"
  assert_contains "$out" 'cannot prove installed content is preserved' 'missing preservation refusal'

  printf 'dirty\n' > "$PROJ/installed"
  apply_overlay "$original" "$default" "$prepared" refs/heads/overlay
  [ "$rc" -eq 1 ] || fail "dirty checkout should refuse: $out"
  [ "$(cat "$PROJ/installed")" = dirty ] || fail "application overwrote tracked edits"
  git -C "$PROJ" checkout -- installed

  printf 'planning-1\n' >> "$PROJ/.git/info/exclude"
  printf 'ignored local data\n' > "$PROJ/planning-1"
  apply_overlay "$original" "$default" "$prepared" refs/heads/overlay
  [ "$rc" -eq 1 ] || fail "ignored collision should refuse: $out"
  [ "$(cat "$PROJ/planning-1")" = 'ignored local data' ] || fail "application overwrote ignored data"
  mv "$PROJ/planning-1" "$TMP_ROOT/overlay/ignored-data"

  cat > "$PROJ/.git/hooks/reference-transaction" <<'SHHOOK'
#!/bin/sh
[ "$1" != prepared ]
SHHOOK
  chmod +x "$PROJ/.git/hooks/reference-transaction"
  apply_overlay "$original" "$default" "$prepared" refs/heads/overlay
  [ "$rc" -eq 1 ] || fail "reference transaction veto should refuse: $out"
  [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail "transaction veto changed the checkout"
  chmod -x "$PROJ/.git/hooks/reference-transaction"

  [ "$(git -C "$PROJ" rev-parse local)" = "$original" ] || fail "refusals moved local"
  [ "$(git -C "$PROJ" rev-parse main)" = "$default" ] || fail "refusals moved main"
  apply_overlay "$original" "$default" "$prepared" refs/heads/overlay
  [ "$rc" -eq 0 ] || fail "prepared overlay did not apply: $out"
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$prepared" ] || fail "active checkout is not at the reviewed head"
  [ "$(git -C "$PROJ" symbolic-ref HEAD)" = refs/heads/local ] || fail "local is no longer checked out"
  [ -z "$(git -C "$PROJ" status --porcelain)" ] || fail "active checkout is dirty after apply"
  [ "$(git -C "$PROJ" rev-parse main)" = "$default" ] || fail "application moved the default"
  [ "$(git -C "$PROJ" diff --name-only "$original" HEAD)" = "$(printf 'planning-%s\n' 1 2 3 4)" ] ||
    fail "installed tree lost content or gained more than the planned files"
  digest=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$bundle")
  assert_contains "$(git -C "$PROJ" reflog -1 --format=%gs local)" \
    "firstmate apply overlay resolution $original -> $prepared base=$default bundle-sha256=$digest" 'missing durable receipt'
  pass "fm-merge-local: a reviewed bundle recovers a conflicted installed overlay and records the exact transition"
)

test_prepared_overlay_resolution

test_conflicting_overlay_keeps_exact_local_entries() (
  make_case overlay-inactive shared unrelated
  local bundle="$TMP_ROOT/overlay-inactive/overlay.bundle" original default prepared
  git -C "$PROJ" config firstmate.localBranch installed
  git -C "$PROJ" checkout -qb installed main^
  printf 'installed conflict resolution\n' > "$PROJ/shared"
  git -C "$PROJ" commit -qam installed
  original=$(git -C "$PROJ" rev-parse HEAD)
  git -C "$PROJ" checkout -q main
  printf 'landed\n' > "$PROJ/landed"
  git -C "$PROJ" add landed
  git -C "$PROJ" commit -qm landed
  default=$(git -C "$PROJ" rev-parse HEAD)
  git -C "$PROJ" checkout -qb overlay main
  git -C "$PROJ" checkout "$original" -- shared
  git -C "$PROJ" commit -qm resolved
  prepared=$(git -C "$PROJ" rev-parse HEAD)
  git -C "$PROJ" bundle create "$bundle" overlay "^$default"
  git -C "$PROJ" checkout -q main
  git -C "$PROJ" branch -D overlay >/dev/null
  printf '%s\n' '- svc [local-only]' > "$HOME_DIR/data/projects.md"
  local out
  out=$(apply_overlay_command primary "$original" "$default" "$prepared" "$bundle" refs/heads/overlay 2>&1) ||
    fail "exact conflict resolution on inactive integration ref did not apply: $out"
  [ "$(git -C "$PROJ" rev-parse installed)" = "$prepared" ] || fail "inactive integration ref did not move"
  [ "$(git -C "$PROJ" rev-parse HEAD)" = "$default" ] || fail "inactive integration changed current HEAD"
  [ "$(git -C "$PROJ" symbolic-ref HEAD)" = refs/heads/main ] || fail "inactive integration switched branches"
  [ "$(cat "$PROJ/shared")" = other ] || fail "inactive integration touched current files"
  [ "$(git -C "$PROJ" show installed:shared)" = 'installed conflict resolution' ] ||
    fail "inactive integration lost local content"
  pass "fm-merge-local: exact local entries prove a conflicting resolution and inactive application leaves HEAD alone"
)

test_conflicting_overlay_keeps_exact_local_entries
