#!/usr/bin/env bash
# The explicit row-scope path uses the real queue producer, drain and grant.
set -eu

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

DRAIN="$ROOT/bin/fm-wake-drain.sh"
GRANT="$ROOT/bin/fm-wake-grant.sh"
LOCAL_KEY=ready-work:primary:result:local-fixture
REMOTE_KEY=procevent:remote-reply-fixture:10

new_home() {
  FM_HOME=$(fm_test_tmproot fm-scoped-wake)
  HOME="$FM_HOME/os-home"
  FM_STATE_OVERRIDE="$FM_HOME/state"
  FM_CONFIG_OVERRIDE="$FM_HOME/config"
  FM_DATA_OVERRIDE="$FM_HOME/data"
  FM_ROOT_OVERRIDE="$FM_HOME"
  FM_DIAGNOSTICS_HOME="$FM_HOME/diagnostics"
  FM_DIAGNOSTICS=1
  FM_LIVE=0
  FM_SUPERVISION_ACTOR=main
  FM_PROCEVENT_CLAIM_ROOT="$FM_HOME/claims"
  TRANSPORT_LOG="$FM_HOME/transport.log"
  export FM_HOME HOME FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE FM_ROOT_OVERRIDE
  export FM_DIAGNOSTICS_HOME FM_DIAGNOSTICS FM_LIVE FM_SUPERVISION_ACTOR TRANSPORT_LOG
  export FM_PROCEVENT_CLAIM_ROOT
  mkdir -p "$HOME" "$FM_STATE_OVERRIDE" "$FM_CONFIG_OVERRIDE" "$FM_DATA_OVERRIDE" "$FM_HOME/bin"
  unset FM_WAKE_QUEUE FM_WAKE_QUEUE_LOCK
  queue="$FM_STATE_OVERRIDE/.wake-queue"
  claim="$FM_STATE_OVERRIDE/.main-eligible-rows"
  marker="$FM_STATE_OVERRIDE/.watcher-down"
  pending="$FM_STATE_OVERRIDE/remote-replies/fixture.cursor"
  # These executables must never be called, even if they would return success.
  cat > "$FM_HOME/bin/ssh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${0##*/}" >> "$TRANSPORT_LOG"
exit 99
SH
  chmod +x "$FM_HOME/bin/ssh"
  local tool
  for tool in scp sftp rsync curl gh gh-axi; do ln -s ssh "$FM_HOME/bin/$tool"; done
  PATH="$FM_HOME/bin:$PATH"
  : > "$TRANSPORT_LOG"
  OUT="$FM_HOME/presentation.out"
  ERR="$FM_HOME/presentation.err"
}

add_local() {
  # The watcher's open obligation keeps this result row live.
  printf '1\n1\nresult:local-fixture\n' > "$FM_STATE_OVERRIDE/.obligation-ready-result-local-fixture"
  append_wake "$FM_STATE_OVERRIDE" check "$LOCAL_KEY" "Local authorized result"
}

add_deferred() {
  append_wake "$FM_STATE_OVERRIDE" check "$REMOTE_KEY" "Deferred remote delivery"
  mkdir -p "${pending%/*}"
  printf '%s\n' schema=fm-remote-reply-cursor.v1 offset=0 \
    prefix_sha256=e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855 > "$pending"
}

fingerprint() { "$DRAIN" --fingerprint-row 1 check "$LOCAL_KEY"; }
present() { "$DRAIN" --select 1 check "$LOCAL_KEY" --fingerprint "$1"; }
ack() { "$DRAIN" --ack 1 --recovery-generation "$1" --fingerprint "$2"; }

generation_from_offer() {
  awk '/^WAKE_ACK_REQUIRED:/ && $(NF-1) == "--fingerprint" { print $(NF-2) }' "$ERR"
}

test_mixed_baseline() (
  new_home
  add_local
  add_deferred
  cp "$queue" "$FM_HOME/original"
  "$DRAIN" > "$OUT" 2> "$ERR" || fail "ordinary drain failed on the mixed fixture"
  cmp -s "$queue" "$FM_HOME/original" || fail "ordinary presentation mutated the original queue"
  cmp -s "$OUT" "$FM_HOME/original" || fail "ordinary drain did not present both notices"
  grep -q -- '--ack 2 --recovery-generation' "$ERR" || fail "ordinary drain did not offer the deferred acknowledgement"
  [ ! -s "$TRANSPORT_LOG" ] || fail "ordinary drain invoked transport"
  pass "ordinary mixed drain presents both rows and offers both acknowledgements"
)

test_scoped_mixed() (
  new_home
  add_local
  add_deferred
  awk -F '\t' '$2 == 2 { print $1 "-" $2 " 0" }' "$queue" > "$FM_STATE_OVERRIDE/.wake-presented"
  cp "$FM_STATE_OVERRIDE/.wake-presented" "$FM_HOME/deferred-presentation"
  cp "$pending" "$FM_HOME/pending-original"
  head -n 1 "$queue" > "$FM_HOME/local-row"
  tail -n 1 "$queue" > "$FM_HOME/deferred-row"
  printf 'incomplete unclassified row' >> "$queue"
  tail -n +2 "$queue" > "$FM_HOME/remaining"
  cp "$queue" "$FM_HOME/original"

  local fp generation
  fp=$(fingerprint) || fail "could not fingerprint the approved row"
  [ "${#fp}" = 64 ] || fail "lookup did not emit only a digest"
  [ ! -e "$claim" ] || fail "lookup claimed a row"
  present "$fp" > "$OUT" 2> "$ERR" || fail "scoped presentation failed"
  cmp -s "$OUT" "$FM_HOME/local-row" || fail "scoped presentation exposed other bytes"
  cmp -s "$queue" "$FM_HOME/original" || fail "scoped presentation rewrote the queue"
  [ "$(cat "$claim")" = 1 ] || fail "scoped presentation claimed another row"
  generation=$(generation_from_offer)
  [ -n "$generation" ] || fail "scoped presentation emitted no generation"
  [ "$(grep -c '^WAKE_ACK_REQUIRED:' "$ERR")" = 1 ] || fail "scoped selection emitted another acknowledgement"
  cp "$marker" "$FM_HOME/handling-marker"
  if "$DRAIN" --ack 2 --recovery-generation "$generation" --fingerprint "$fp" > "$OUT" 2> "$ERR"; then
    fail "the local proof accepted a different sequence"
  fi
  if ack unrelated-generation "$fp" > "$OUT" 2> "$ERR"; then fail "the proof accepted another generation"; fi
  ack "$generation" "$fp" > "$OUT" 2> "$ERR" || fail "scoped acknowledgement failed"
  [ ! -s "$OUT" ] || fail "acknowledgement re-presented a notice"
  cmp -s "$queue" "$FM_HOME/remaining" || fail "scoped acknowledgement changed out-of-scope queue bytes"
  cmp -s "$marker" "$FM_HOME/handling-marker" || fail "scoped acknowledgement retired the pending recovery episode"
  cmp -s "$pending" "$FM_HOME/pending-original" || fail "scoped acknowledgement changed the deferred receipt"
  grep -qxF "$(cat "$FM_HOME/deferred-presentation")" "$FM_STATE_OVERRIDE/.wake-presented" \
    || fail "scoped presentation changed the deferred presentation state"
  if ack "$generation" "$fp" > "$OUT" 2> "$ERR"; then fail "repeated scoped acknowledgement was accepted"; fi
  if present "$fp" > "$OUT" 2> "$ERR"; then fail "a consumed row was presented again"; fi
  [ ! -s "$OUT" ] || fail "retry presented content"
  cmp -s "$queue" "$FM_HOME/remaining" || fail "retry changed the deferred queue"
  "$DRAIN" > "$OUT" 2> "$ERR" || fail "ordinary follow-up drain failed"
  cmp -s "$OUT" "$FM_HOME/deferred-row" || fail "the deferred row disappeared or the local row returned"
  [ ! -s "$TRANSPORT_LOG" ] || fail "scoped mixed flow invoked transport"
  pass "scoped presentation and one acknowledgement preserve deferred bytes, receipt and pending generation"
)

test_identity_actor_and_failed_presentation() (
  new_home
  add_local
  local fp generation
  fp=$(fingerprint) || fail "could not fingerprint the control row"
  if "$DRAIN" --select 1 check wrong-key --fingerprint "$fp" > "$OUT" 2> "$ERR"; then fail "wrong key accepted"; fi
  cp "$queue" "$FM_HOME/original"
  printf '1\t1\tcheck\tdifferent\tambiguous\n' >> "$queue"
  if present "$fp" > "$OUT" 2> "$ERR"; then fail "ambiguous sequence accepted"; fi
  printf '1\t1\tcheck\t%s\treplacement\n' "$LOCAL_KEY" > "$queue"
  if present "$fp" > "$OUT" 2> "$ERR"; then fail "replacement row accepted a stale fingerprint"; fi
  cp "$FM_HOME/original" "$queue"
  "$GRANT" activate "$$" fixture || fail "could not activate a live branch grant"
  "$GRANT" publish fixture 1 || fail "could not publish a live branch grant"
  if present "$fp" > "$OUT" 2> "$ERR"; then fail "main selected a branch-owned row"; fi
  if FM_SUPERVISION_ACTOR=branch present "$fp" > "$OUT" 2> "$ERR"; then fail "branch accepted the main-only mode"; fi
  "$GRANT" release fixture || fail "could not release the branch grant"

  # Redirect stdout to a read-only descriptor to exercise a real failed write.
  if present "$fp" 1</dev/null 2> "$ERR"; then fail "failed write minted proof"; fi
  [ ! -e "$claim" ] || fail "failed write claimed the row"
  generation=$(awk '{ print $NF }' "$marker")
  if ack "${generation##*:}" "$fp" > "$OUT" 2> "$ERR"; then fail "an unpresented row was acknowledged"; fi
  cmp -s "$queue" "$FM_HOME/original" || fail "the refusal changed the queue"

  # The portable Bash timeout path covers hosts without GNU timeout.
  FM_TIMEOUT_MECHANISM_OVERRIDE=bash present "$fp" > "$OUT" 2> "$ERR" || fail "portable scoped presentation failed"
  cmp -s "$OUT" "$FM_HOME/original" || fail "single-row control did not present the entire selected row"
  generation=$(generation_from_offer)
  ack "$generation" "$fp" > "$OUT" 2> "$ERR" || fail "single-row control could not acknowledge"
  [ ! -s "$queue" ] || fail "single-row control left a consumed row"
  [ ! -s "$OUT" ] || fail "single-row control re-presented a consumed row"
  grep -q '^acked:' "$marker" || fail "single-row control did not retire the recovery marker"
  [ ! -s "$TRANSPORT_LOG" ] || fail "single-row control invoked transport"
  pass "scoped selection checks identity, grant and successful output before acknowledgement"
)

install_hook_declarations() {
  mkdir -p "$FM_HOME/.claude" "$FM_HOME/.codex"
  cp "$ROOT/.claude/settings.json" "$FM_HOME/.claude/settings.json"
  cp "$ROOT/.codex/hooks.json" "$FM_HOME/.codex/hooks.json"
}

start_primary() {
  local harness=$1
  cp "$(command -v sleep)" "$FM_HOME/bin/$harness"
  "$FM_HOME/bin/$harness" 900 &
  primary_pid=$!
  printf '%s\n' "$primary_pid" > "$FM_STATE_OVERRIDE/.lock"
  # Wait for exec so the control exercises the live owner and not the shell
  # that is about to exec it.
  local inspection attempt
  for attempt in {1..50}; do
    inspection=$("$ROOT/bin/fm-lock.sh" status)
    if [ "$inspection" = "lock: held by live harness pid $primary_pid" ]; then
      return 0
    fi
    sleep 0.1
  done
  fail "did not establish the live $harness primary: $inspection"
}

stop_primary() {
  [ -n "${primary_pid:-}" ] || return 0
  kill "$primary_pid" 2>/dev/null || true
  wait "$primary_pid" 2>/dev/null || true
  primary_pid=
}

record_codex_selection() {
  PYTHONPATH="$ROOT/bin" python3 -B - "$FM_STATE_OVERRIDE" "$primary_pid" <<'PY'
from pathlib import Path
import sys
from fm_codex_process import record_selection

path, _ = record_selection(Path(sys.argv[1]), int(sys.argv[2]))
print(path)
PY
}

write_legacy_selection() {
  local pid=$1 identity=$2 file="$FM_CONFIG_OVERRIDE/codex-native-supervision.json"
  jq -n --arg pid "$pid" --arg identity "$identity" --arg executable "$FM_HOME/bin/codex" \
    '{schema:1,cli_version:"0.164.0",owner_pid:$pid,owner_identity:$identity,executable:$executable}' > "$file"
  chmod 600 "$file"
}

test_primary_without_receiver_can_use_fallback() (
  new_home
  trap stop_primary EXIT
  install_hook_declarations
  start_primary codex
  add_local
  cp "$queue" "$FM_HOME/original"

  "$DRAIN" > "$OUT" 2> "$ERR" || fail "manual fallback failed"
  cmp -s "$OUT" "$FM_HOME/original" || fail "hook files for an unbound Codex primary suppressed its manual fallback"
  write_legacy_selection "$$" retired-owner
  for config in absent enabled; do
    [ "$config" != enabled ] || printf 'claude\n' > "$FM_CONFIG_OVERRIDE/supervision-host"
    "$DRAIN" > "$OUT" 2> "$ERR" || fail "fallback failed with a retained legacy selection and host $config"
    cmp -s "$OUT" "$FM_HOME/original" || fail "retained legacy selection hid a notice with host $config"
  done
  local generation
  generation=$(fm_test_wake_generation "$ERR")
  [ -n "$generation" ] || fail "fallback emitted no acknowledgement"
  "$DRAIN" --ack 1 --recovery-generation "$generation" || fail "fallback acknowledgement failed"
  [ ! -s "$queue" ] || fail "fallback acknowledgement left its row pending"
  [ -s "$FM_CONFIG_OVERRIDE/codex-native-supervision.json" ] || fail "fallback deleted the retained selection"
  pass "an ordinary Codex owner can present and acknowledge with a retained selection and either host setting"
)

test_hook_owner_refuses_manual_ack() (
  set -o pipefail
  new_home
  trap stop_primary EXIT
  add_local
  add_deferred
  local fp generation ordinary_generation selection harness expected identity
  local -a harnesses=(claude codex codex-unverified)
  if [ "$(uname -s)" = Linux ]; then harnesses+=(codex-legacy codex-legacy-unverified); fi
  harnesses+=(unknown)
  fp=$(fingerprint) || fail "could not fingerprint the legacy row"
  present "$fp" > "$OUT" 2> "$ERR" || fail "could not seed a legacy scoped claim"
  generation=$(generation_from_offer)
  "$DRAIN" > "$OUT" 2> "$ERR" || fail "could not seed a legacy ordinary claim"
  ordinary_generation=$(fm_test_wake_generation "$ERR")
  [ -n "$generation" ] && [ -n "$ordinary_generation" ] || fail "legacy claims have no generations"
  cp "$queue" "$FM_HOME/original"

  install_hook_declarations
  for harness in "${harnesses[@]}"; do
    expected='requires a native hook receipt'
    case "$harness" in
      claude) start_primary claude ;;
      codex)
        start_primary codex
        selection=$(record_codex_selection) || fail "could not register the live launcher selection"
        [ ! -e "$FM_STATE_OVERRIDE/.codex-native-binding.json" ] ||
          fail "the launcher selection fixture unexpectedly has a thread binding"
        ;;
      codex-unverified)
        expected='primary receiver is unverified'
        printf '%s\n' '{}' > "$selection"
        ;;
      codex-legacy)
        rm -f -- "$selection"
        # The current owner selects legacy migration even without a thread binding.
        identity=$(bash -c '. "$1"; fm_pid_identity "$2"' _ "$ROOT/bin/fm-wake-lib.sh" "$primary_pid")
        write_legacy_selection "$primary_pid" "$identity"
        ;;
      codex-legacy-unverified)
        expected='primary receiver is unverified'
        write_legacy_selection "$primary_pid" obsolete-owner
        ;;
      unknown)
        expected='primary receiver is unverified'
        rm -f -- "$FM_CONFIG_OVERRIDE/codex-native-supervision.json" "$FM_STATE_OVERRIDE/.lock"
        mkdir "$FM_STATE_OVERRIDE/.lock"
        ;;
    esac
    "$DRAIN" 2>&1 | awk '/^WAKE_ACK_REQUIRED:/' > "$OUT" || fail "$harness ordinary drain failed"
    if "$DRAIN" --ack 2 --recovery-generation "$ordinary_generation" >/dev/null 2>"$ERR"; then
      fail "$harness accepted a historical command after a filtered drain"
    fi
    grep -Fq "$expected" "$ERR" || fail "$harness did not report the expected receiver status"
    [ ! -s "$OUT" ] || fail "$harness ordinary output offered a manual acknowledgement"
    if present "$fp" > "$OUT" 2> "$ERR" || ack "$generation" "$fp" > "$OUT" 2> "$ERR"; then
      fail "$harness accepted a historical fingerprint for presentation or acknowledgement"
    fi
    cmp -s "$queue" "$FM_HOME/original" || fail "$harness manual drain changed the preserved queue"
    case "$harness" in claude|codex-legacy-unverified) stop_primary ;; esac
  done
  pass "native Claude, both Codex selectors and unverifiable owners preserve historical rows"
)

test_native_delivery_receipt() (
  new_home
  trap stop_primary EXIT
  # shellcheck source=/dev/null # Separate lint root; source inside the isolated fixture.
  . "$ROOT/bin/fm-wake-lib.sh"
  local attempt="$FM_HOME/attempt.jsonl" receipt="$FM_HOME/receipt.jsonl" body expected
  local generation=winner retired_pattern=$FM_WAKE_RETIRED_CHECK_PATTERN
  # shellcheck disable=SC2329 # Invoked by the receipt API as its verifier.
  verified_adapter() { [ "$1" = main ] && [ "$generation" = winner ]; }

  # A legacy signal has lost its original source. A current signal retains
  # what it captured, even when a later line changes the task's latest state.
  append_wake "$FM_STATE_OVERRIDE" signal missing.status 'legacy signal'
  printf '%s\n' 'blocked [key=alpha]: missing material' > "$FM_STATE_OVERRIDE/active.status"
  append_wake "$FM_STATE_OVERRIDE" signal active.status 'current signal'
  printf '%s\n' 'needs-decision [key=beta]: choose a format' >> "$FM_STATE_OVERRIDE/active.status"
  body=$(python3 -c 'print("INICIO-" + ("á🙂" * 3000) + "-FIN")')
  append_wake "$FM_STATE_OVERRIDE" check future-hold-dated "$body"
  append_wake "$FM_STATE_OVERRIDE" check future-hold-dated 'second notice, same key'
  append_wake "$FM_STATE_OVERRIDE" check branch-row 'reserved for branch'
  add_deferred
  : > "$FM_CONFIG_OVERRIDE/local-operation"
  "$GRANT" activate "$$" fixture || fail "could not activate branch grant"
  "$GRANT" publish fixture 5 || fail "could not reserve branch row"
  cp "$queue" "$FM_HOME/original"
  cp "$marker" "$FM_HOME/original-marker"
  # A receipt begun by the previous version must still settle after upgrade.
  FM_WAKE_RETIRED_CHECK_PATTERN='^$'
  fm_wake_delivery_snapshot main > "$attempt" || fail "could not snapshot the native queue"
  jq -es 'map(.sequence) == ["1","2","3","4"]' "$attempt" >/dev/null || fail "snapshot lost a duplicate or included a held row"
  jq -er 'select(.sequence == "3") | .body' "$attempt" > "$OUT" || fail "large body missing"
  expected=$(awk -F '\t' '$2 == 3' "$queue")
  [ "$(cat "$OUT")" = "$expected" ] || fail "large UTF-8 body differs from queued bytes"
  jq -er 'select(.sequence == "1") | .body' "$attempt" | grep -qF 'Legacy status unavailable' \
    || fail "legacy status absence was not visible"
  expected=$(awk -F '\t' '$2 == 2' "$queue")
  jq -es --arg prefix "$expected" '
    any(.[]; .sequence == "2" and (.body | startswith($prefix) and contains("[key=alpha] blocked: missing material")
      and contains("[key=beta] needs-decision: choose a format")))
  ' "$attempt" >/dev/null || fail "captured status or either open decision is missing"
  fm_wake_delivery_snapshot branch > "$OUT" || fail "branch could not read its grant"
  jq -es 'map(.sequence) == ["5"]' "$OUT" >/dev/null || fail "branch read another actor's rows"
  FM_WAKE_RETIRED_CHECK_PATTERN=$retired_pattern
  fm_wake_delivery_snapshot main > "$OUT" || fail "could not snapshot after upgrade"
  jq -es 'map(.sequence) == ["1","2"]' "$OUT" >/dev/null || fail "the retired rows were offered again"
  # The native view sheds rows no actor can consume, as the drain does, and
  # writes nothing else.
  awk -F '\t' '$2 != 3 && $2 != 4' "$FM_HOME/original" > "$FM_HOME/purged"
  cmp -s "$queue" "$FM_HOME/purged" && cmp -s "$marker" "$FM_HOME/original-marker" \
    && [ ! -e "$claim" ] && [ ! -e "$FM_STATE_OVERRIDE/.status-presentation-cursor" ] ||
    fail "selection kept retired rows or wrote a claim, cursor or other queue state"
  # The receipt checks below settle the rows that attempt carried.
  cp "$FM_HOME/original" "$queue"

  # Retain the original plus a newly enqueued row, a row moved to the branch
  # and a partial transport attempt. Only sequence 3 has complete proof.
  append_wake "$FM_STATE_OVERRIDE" check concurrent 'queued after snapshot'
  "$GRANT" release fixture || fail "could not release the previous branch grant"
  "$GRANT" publish fixture 4 5 || fail "could not move a row to the branch"
  cp "$queue" "$FM_HOME/after-append"
  jq -c 'select(.sequence == "3") | .body |= .[0:32]' "$attempt" > "$receipt"
  if fm_wake_delivery_retire main "$attempt" "$receipt" verified_adapter 2>"$ERR"; then
    fail "truncated body is admissible"
  fi
  jq -c 'select(.sequence == "3" or .sequence == "4")' "$attempt" > "$receipt"
  generation=obsolete
  if fm_wake_delivery_retire main "$attempt" "$receipt" verified_adapter; then
    fail "obsolete adapter generation is admissible"
  fi
  generation=winner
  awk -F '\t' 'BEGIN { OFS="\t" } $2 == 3 { $5="replacement with the same sequence" } { print }' \
    "$FM_HOME/after-append" > "$queue"
  cp "$queue" "$FM_HOME/replaced"
  fm_wake_delivery_retire main "$attempt" "$receipt" verified_adapter || fail "revalidating a replaced row failed"
  cmp -s "$queue" "$FM_HOME/replaced" || fail "an old receipt removed a replacement row"
  cp "$FM_HOME/after-append" "$queue"
  if (
    # shellcheck disable=SC2329 # Invoked by the transaction under test.
    _fm_atomic_replace() { return 1; }
    fm_wake_delivery_retire main "$attempt" "$receipt" verified_adapter
  ); then
    fail "failed atomic write reported success"
  fi
  cmp -s "$queue" "$FM_HOME/after-append" || fail "a failed attempt changed the queue"
  # The former owner must be releasable when the successor acknowledges its
  # last queued row even if another owed row has already left the queue.
  start_primary codex
  _fm_wake_require_session_lock
  local relay_proof="$FM_STATE_OVERRIDE/.lock-retired.$$" identity
  identity=$(fm_session_lock_retirement_identity "$primary_pid") || fail "could not identify the successor"
  printf '%s\n' former-identity "$primary_pid" "$FM_HOME/relay-start" "$identity" 'pending 3 999' > "$relay_proof"
  fm_wake_delivery_retire main "$attempt" "$receipt" verified_adapter || fail "valid native receipt was rejected"
  assert_equals acknowledged "$(sed -n 5p "$relay_proof")" "native receipt left the former owner waiting"
  awk -F '\t' '$2 != 3' "$FM_HOME/after-append" > "$FM_HOME/remaining"
  cmp -s "$queue" "$FM_HOME/remaining" || fail "retirement changed another row"
  fm_wake_delivery_retire main "$attempt" "$receipt" verified_adapter || fail "receipt retry failed"
  cmp -s "$queue" "$FM_HOME/remaining" || fail "receipt retry touched pending rows"
  pass "native receipt preserves UTF-8, captured context, grants and concurrent appends across failures"
)

# A receipt proves the actor saw the row. When the row's result settles
# between the offer and the receipt and then becomes live again, the row must
# already be gone instead of being offered a second time.
test_receipt_retires_row_settled_after_offer() (
  new_home
  # shellcheck source=/dev/null # Separate lint root; source inside the isolated fixture.
  . "$ROOT/bin/fm-wake-lib.sh"
  local attempt="$FM_HOME/attempt.jsonl" receipt="$FM_HOME/receipt.jsonl"
  local action="$FM_STATE_OVERRIDE/primary-actions/fixture-task/apply"
  # shellcheck disable=SC2329 # Invoked by the receipt API as its verifier.
  verified_adapter() { [ "$1" = main ]; }
  mkdir -p "${action%/*}"
  printf '%s\n' 'apply the fixture branch' > "$action"
  append_wake "$FM_STATE_OVERRIDE" check primary-action:fixture-task:apply 'SETTLED AFTER OFFER'
  append_wake "$FM_STATE_OVERRIDE" check concurrent 'still owed'
  fm_wake_delivery_snapshot main > "$attempt" || fail "could not snapshot the queue"
  jq -es 'map(.sequence) == ["1","2"]' "$attempt" >/dev/null || fail "the live action row was not offered"
  jq -c 'select(.sequence == "1")' "$attempt" > "$receipt"

  # The action resolves after the offer and before the receipt.
  rm -f -- "$action"
  fm_wake_delivery_retire main "$attempt" "$receipt" verified_adapter || fail "the receipt was rejected"
  awk -F '\t' '$2 == 1' "$queue" | grep -q . && fail "a received row stayed queued after its result settled"
  awk -F '\t' '$2 == 2' "$queue" | grep -q . || fail "retirement removed a row the receipt did not name"

  # The same action opens again: the received row must not come back.
  printf '%s\n' 'apply the fixture branch' > "$action"
  fm_wake_delivery_snapshot main > "$attempt" || fail "could not snapshot after the action reopened"
  jq -es 'map(.sequence) == ["2"]' "$attempt" >/dev/null || fail "a received row was offered again"
  pass "a receipt retires a row whose result settled after the offer, so it is not offered again"
)

test_remote_receipt_retires_only_its_queue_row() (
  new_home
  add_deferred
  local inbox="$FM_STATE_OVERRIDE/procevent-inbox"
  mkdir -p "$inbox"
  : > "$inbox/remote-reply-fixture.10.result"
  : > "$inbox/remote-reply-fixture.11.result"
  printf 'remote-reply\n' > "$inbox/remote-reply-fixture.10.adapter"
  printf 'remote-reply\n' > "$inbox/remote-reply-fixture.11.adapter"
  "$ROOT/bin/fm-procevent.sh" handled remote-reply-fixture 10 >/dev/null
  # shellcheck source=/dev/null # The wake library is a separate lint root.
  . "$ROOT/bin/fm-wake-lib.sh"
  assert_equals 0 "$(fm_wake_actor_pending_count main)" "handled row counted as main work"
  assert_equals 0 "$(fm_wake_actor_pending_presence main)" "handled row asked main to drain"
  (
    # shellcheck disable=SC2329 # Called by the sourced queue counter.
    awk() { return 2; }
    assert_equals 1 "$(fm_wake_actor_pending_count main)" "failed count looked drained"
    assert_equals 1 "$(fm_wake_actor_pending_presence main)" "failed count suppressed guard work"
  )
  "$GRANT" activate "$$" fixture || fail "could not activate a branch grant for the remote rows"
  "$GRANT" publish fixture 1 || fail "could not reserve the handled row"
  assert_equals 0 "$(fm_wake_actor_pending_count branch)" "handled row counted as branch work"
  assert_equals 0 "$(fm_wake_actor_pending_presence branch)" "handled row asked the branch to drain"
  "$GRANT" release fixture || fail "could not release the single-row branch grant"
  append_wake "$FM_STATE_OVERRIDE" check procevent:remote-reply-fixture:11 "Pending remote delivery"
  "$GRANT" publish fixture 1 2 || fail "could not reserve both remote rows"
  assert_equals 0 "$(fm_wake_actor_pending_presence main)" "main counted a branch reservation"
  assert_equals 1 "$(fm_wake_actor_pending_count branch)" "branch did not count only the pending reply"
  assert_equals 1 "$(fm_wake_actor_pending_presence branch)" "branch missed the pending reply"
  "$GRANT" release fixture || fail "could not release the branch grant"
  append_wake "$FM_STATE_OVERRIDE" check procevent:remote-reply-fixture:launch-failed:episode "Source warning"
  assert_equals 2 "$(fm_wake_actor_pending_count main)" "main did not count only the pending reply and warning"
  assert_equals 1 "$(fm_wake_actor_pending_presence main)" "main missed the pending reply and warning"
  cp "$queue" "$FM_HOME/original"

  touch "$FM_CONFIG_OVERRIDE/local-operation"
  "$DRAIN" > "$OUT" 2> "$ERR" || fail "local-operation drain failed"
  cmp -s "$queue" "$FM_HOME/original" || fail "local-operation drain rewrote deferred rows"
  [ ! -s "$OUT" ] || fail "local-operation drain presented a deferred row"
  rm -f -- "$FM_CONFIG_OVERRIDE/local-operation"

  tail -n +2 "$FM_HOME/original" > "$FM_HOME/remaining"
  "$DRAIN" > "$OUT" 2> "$ERR" || fail "drain failed after local operation ended"
  cmp -s "$queue" "$FM_HOME/remaining" || fail "drain kept the handled row or removed a live row"
  cmp -s "$OUT" "$FM_HOME/remaining" || fail "drain presented an obsolete remote wake"
  local key=procevent:remote-reply-fixture:11 fp generation
  fp=$("$DRAIN" --fingerprint-row 2 check "$key") || fail "could not fingerprint the pending row"
  "$DRAIN" --select 2 check "$key" --fingerprint "$fp" > "$OUT" 2> "$ERR" \
    || fail "could not present the pending row"
  generation=$(generation_from_offer)
  [ -n "$generation" ] || fail "pending presentation did not offer an acknowledgement"
  "$ROOT/bin/fm-procevent.sh" handled remote-reply-fixture 11 >/dev/null
  "$DRAIN" --ack 2 --recovery-generation "$generation" --fingerprint "$fp" > "$OUT" 2> "$ERR" \
    || fail "handled receipt interfered with the scoped queue acknowledgement"
  cmp -s "$queue" <(tail -n 1 "$FM_HOME/remaining") || fail "acknowledgement left the row or removed the source warning"
  [ ! -s "$TRANSPORT_LOG" ] || fail "retiring the handled wake invoked transport"
  pass "drain preserves deferred rows, then retires only the handled generation"
)

if [ "${FM_WAKE_QUEUE_CASE:-}" = receipt ]; then
  test_native_delivery_receipt
  test_receipt_retires_row_settled_after_offer
  exit 0
fi

if [ "${FM_WAKE_QUEUE_CASE:-}" = receiver ]; then
  test_primary_without_receiver_can_use_fallback
  test_hook_owner_refuses_manual_ack
  exit 0
fi

if [ "${FM_WAKE_QUEUE_CASE:-}" = remote ]; then
  test_remote_receipt_retires_only_its_queue_row
  exit 0
fi

test_shared_eligibility_and_clocks_after_upgrade() (
  new_home
  local now epoch attempt action selected receipt generation
  now=$(date +%s)
  epoch=$((now - 900))
  action="$FM_STATE_OVERRIDE/primary-actions/worker/review"
  mkdir -p "${action%/*}"
  printf 'review the branch\n' > "$action"
  printf 'paused: worker testing until 2099-12-08T19:00Z\n' > "$FM_STATE_OVERRIDE/worker.status"

  # The installed version left a five-field row and a two-field hold record.
  printf '%s\t1\tcheck\tprimary-action:worker:review\tcheck: action for the primary: worker (review): review the branch\n' "$epoch" > "$queue"
  printf '%s-1 0\n' "$epoch" > "$FM_STATE_OVERRIDE/.wake-presented"
  append_wake "$FM_STATE_OVERRIDE" check primary-action:worker:review     'check: action for the primary: worker (review): review the branch'
  attempt="$FM_HOME/native-attempt"
  receipt="$FM_HOME/native-receipt"

  # shellcheck disable=SC2016 # The child sources the real watcher.
  FM_WAKE_BATCH_SECONDS=600 bash -c '
    . "$1"
    main_has_eligible_queued_row exact "$2"
  ' _ "$ROOT/bin/fm-watch.sh" "$(awk -F '\t' 'END { print $1 "-" $2 }' "$queue")" ||
    fail "a due action waits behind the worker or the retired batching interval"
  # shellcheck source=/dev/null # Separate lint root, sourced inside the temporary home.
  . "$ROOT/bin/fm-wake-lib.sh"
  [ "$(fm_wake_actor_pending_count main)" = 2 ] || fail "the read-only reminder disagreed with watcher eligibility"
  fm_wake_delivery_snapshot main > "$attempt" || fail "native offer failed on an updated queue"
  jq -es 'map(.sequence) == ["1","2"]' "$attempt" >/dev/null ||
    fail "the offer omitted an eligible row from the upgraded queue"
  jq -c 'select(.sequence == "2")' "$attempt" > "$receipt"

  # The RPC proves the complete input while the row is still unacknowledged.
  # shellcheck disable=SC2329 # The shared receipt API invokes this verifier.
  verified_adapter() { [ "$1" = main ]; }
  now=$(date +%s)
  fm_wake_delivery_retire main "$attempt" "$receipt" verified_adapter "$now" codex-rpc observe ||
    fail "native presentation observation failed"
  [ "$(wc -l < "$queue")" -eq 2 ] || fail "observing presentation retired an unacknowledged row"
  fm_wake_delivery_retire main "$attempt" "$receipt" verified_adapter "$now" codex-rpc ||
    fail "native acknowledgement failed"
  [ "$(cut -f2 "$queue")" = 1 ] || fail "acknowledgement consumed a different row"
  "$DRAIN" > "$OUT" 2> "$ERR" || fail "fallback did not read a legacy queue row"
  grep -q 'review the branch' "$OUT" || fail "fallback did not present the old action"
  selected="$FM_DIAGNOSTICS_HOME/firstmate/events.jsonl"
  generation=$(awk -F 'recovery-generation ' '/^WAKE_ACK_REQUIRED:/ {split($2,a," "); print a[1]; exit}' "$ERR")
  "$DRAIN" --ack 1 --recovery-generation "$generation" > "$OUT" 2> "$ERR" || fail "fallback acknowledgement failed"
  jq -es --arg legacy "$epoch-1" '
    map(select(.e == "wake.present")) as $presented |
    map(select(.e == "wake.ack")) as $ack |
    ($presented | length) == 2 and ($ack | length) == 2 and
    ($presented[0] | .proof == "codex-rpc" and (.eligible_age_s | type) == "number") and
    ($presented[1] | .row == $legacy and .proof == "fallback-output" and
      .age_s >= 900 and (has("eligible_age_s") | not)) and
    all($presented[]; . as $p | any($ack[]; .row == $p.row and .acknowledged_at >= $p.presented_at))
  ' "$selected" >/dev/null || fail "presentation and acknowledgement did not preserve the clock, proof or legacy uncertainty"
  pass "upgrade preserves legacy notices and records one presentation per row across native receipt and fallback"
)

test_native_snapshot_purges_after_relay_acknowledgement() (
  new_home
  trap stop_primary EXIT
  start_primary codex
  # shellcheck source=/dev/null # Separate lint root, sourced inside the temporary home.
  . "$ROOT/bin/fm-wake-lib.sh"
  # shellcheck source=/dev/null # Separate lint root, sourced inside the temporary home.
  . "$ROOT/bin/fm-session-lock-lib.sh"
  local former_pid identity start="$FM_STATE_OVERRIDE/relay-start.fixture" record
  local attempt="$FM_HOME/relay-attempt" receipt="$FM_HOME/relay-receipt"
  sleep 0 & former_pid=$!
  wait "$former_pid"
  identity=$(fm_session_lock_retirement_identity "$primary_pid") || fail "could not identify the successor"
  record="$FM_STATE_OVERRIDE/.lock-retired.$former_pid"
  printf 'started\n' > "$start"
  printf '%s\n' former-identity "$primary_pid" "$start" "$identity" 'pending 1' > "$record"
  add_local
  fm_wake_append check obligation:status-handled 'already handled'
  fm_wake_append check obligation:status-shown 'shown and awaiting acknowledgement'
  printf '3 abc 1.2.x\n' > "$FM_STATE_OVERRIDE/.wake-scoped-presentations"
  cp "$queue" "$FM_HOME/before"
  fm_wake_delivery_snapshot main > "$attempt" || fail "pending relay snapshot failed"
  cmp -s "$queue" "$FM_HOME/before" || fail "the snapshot purged while the relay still owed an acknowledgement"

  jq -ce 'select(.sequence == "1")' "$attempt" > "$receipt" || fail "the snapshot omitted the owed row"
  # shellcheck disable=SC2329 # The shared receipt API invokes this verifier.
  verified_adapter() { [ "$1" = main ]; }
  fm_wake_delivery_retire main "$attempt" "$receipt" verified_adapter || fail "the successor failed to retire the owed row"
  assert_equals acknowledged "$("$ROOT/bin/fm-lock.sh" transfer-ack "$start" "$primary_pid")" \
    "the outgoing primary could not verify acknowledgement"
  fm_session_lock_retired_prune "$FM_STATE_OVERRIDE"
  [ -f "$record" ] || fail "pruning lost the acknowledged record"
  kill -0 "$primary_pid" || fail "the successor is no longer alive"
  fm_wake_append check new 'queued after acknowledgement'

  printf 'truncated\n' > "$record.incomplete"
  cp "$queue" "$FM_HOME/before"
  fm_wake_delivery_snapshot main >/dev/null || fail "mixed relay snapshot failed"
  cmp -s "$queue" "$FM_HOME/before" || fail "the snapshot purged with an unverifiable transfer"
  rm -f -- "$record.incomplete"

  fm_wake_delivery_snapshot main > "$OUT" || fail "acknowledged relay snapshot failed"
  jq -es 'map(.sequence) == ["4"]' "$OUT" >/dev/null || fail "the snapshot changed wake eligibility"
  assert_equals '3 4 ' "$(cut -f2 "$queue" | tr '\n' ' ')" \
    "the acknowledged relay should purge only the already-handled row"
  assert_equals acknowledged "$("$ROOT/bin/fm-lock.sh" transfer-ack "$start" "$primary_pid")" \
    "the purge disturbed the retained transfer proof"
  pass "native snapshots resume purging after acknowledgement while the successor and its retirement record remain"
)

test_operator_focus_and_held_delivery() (
  new_home
  local STATE=$FM_STATE_OVERRIDE row file before="$FM_HOME/before"
  # shellcheck source=/dev/null
  . "$ROOT/bin/fm-wake-lib.sh"
  # shellcheck disable=SC2329 # The native receipt API calls this verifier.
  verified_focus() { [ "$1" = main ]; }
  printf 'needs-decision [key=access]: RETAINED-QUESTION\n' > "$STATE/side.status"
  printf 'done: REVIEW-ONE\n' > "$STATE/first.status"
  printf 'done: REVIEW-TWO\n' > "$STATE/second.status"
  fm_wake_append signal side.status 'signal: side.status'
  fm_wake_append signal first.status 'signal: first.status'
  fm_wake_append signal second.status 'signal: second.status'
  cp "$queue" "$before"
  printf '%s\n' 100 'Active review' first second > "$STATE/.pause-general"
  fm_wake_delivery_snapshot main > "$OUT" || fail 'focused native selection failed'
  jq -es 'map(.sequence) == ["2","3"] and (map(.body) | join(" ") |
      contains("REVIEW-ONE") and contains("REVIEW-TWO") and (contains("RETAINED-QUESTION")|not))' "$OUT" >/dev/null ||
    fail "operator focus leaked unrelated work or lost a completion: $(cat "$OUT")"
  cmp "$queue" "$before" || fail 'a view mutated deferred work'
  fm_wake_delivery_retire main "$OUT" "$OUT" verified_focus || fail 'cannot confirm active completions'
  [ "$(wc -l < "$queue")" -eq 1 ] || fail 'held work lost its durable row'
  printf 'working: unrelated activity\n' >> "$STATE/side.status"
  [ -z "$(fm_wake_delivery_snapshot main)" ] || fail 'progress implicitly lifted focus'
  mv "$STATE/.pause-general" "$FM_HOME/old-focus"
  file="$FM_DATA_OVERRIDE/backlog.md"
  printf '# Backlog\n\n## In flight\n\n- [ ] side - Keep (kind: ship) (hold: Operator pause) (hold-kind: parked)\n\n## Queued\n\n## Done\n' > "$file"
  [ -z "$(fm_wake_delivery_snapshot main)" ] || fail 'a parked operator hold leaked a decision'
  [ "$(fm_wake_actor_pending_count main)" = 0 ] || fail 'held decision scheduled an empty turn'
  printf '# Backlog\n\n## In flight\n\n- [ ] side - Keep (kind: ship)\n\n## Queued\n\n## Done\n' > "$file"
  fm_wake_delivery_snapshot main > "$OUT" || fail 'cannot present the recovered question'
  row=$(jq -sr 'map(select(.body|contains("RETAINED-QUESTION")))|length' "$OUT")
  [ "$row" = 1 ] || fail 'resume must expose one decision'
  fm_wake_delivery_retire main "$OUT" "$OUT" verified_focus || fail 'cannot acknowledge a resumed question'
  [ ! -s "$queue" ] && [ -z "$(fm_wake_delivery_snapshot main)" ] || fail 'a decision was replayed after its receipt'
  grep -qF RETAINED-QUESTION "$STATE/side.status" || fail 'lost the underlying decision'
  pass 'focus and explicit holds survive activity and relay, active completions pass and release restores the question once'
)

test_status_signals_do_not_rewind() (
  new_home
  local STATE=$FM_STATE_OVERRIDE
  # shellcheck source=/dev/null
  . "$ROOT/bin/fm-wake-lib.sh"
  local path="$STATE/item.status" manifest="$FM_HOME/manifest" before="$FM_HOME/before" seen
  # shellcheck disable=SC2329 # Verifier callback for the native receipt transition.
  verified_replay() { [ "$1" = main ]; }
  python3 - "$path" <<'PY'
import sys
from pathlib import Path
Path(sys.argv[1]).write_text('working: OLD-PROGRESS ' + 'a' * 89000 + '\nresolved [key=closed]: finished\n')
PY
  fm_wake_status_mark_current "$STATE" "$path"
  fm_wake_append signal item.status 'already classified'
  [ "$(wc -c < "$queue")" -lt 512 ] || fail "classified history was captured again"
  printf '100\t2\tsignal\titem.status\tlegacy row\n' >> "$queue"
  fm_wake_delivery_snapshot main > "$manifest"
  if grep -Fq OLD-PROGRESS "$manifest"; then fail 'native receipt replayed classified history'; fi
  "$DRAIN" > "$OUT" 2> "$ERR" || fail 'drain failed'
  if grep -Fq OLD-PROGRESS "$OUT"; then fail 'drain replayed classified history'; fi
  fm_wake_delivery_retire main "$manifest" "$manifest" verified_replay
  [ ! -s "$queue" ] || fail 'caught-up signals did not settle'

  printf 'needs-decision [key=format]: choose a format\n' >> "$path"
  fm_wake_status_mark_current "$STATE" "$path"
  printf 'working: CURRENT-UPDATE\n' >> "$path"
  fm_wake_append signal item.status 'fresh signal'
  fm_wake_status_mark_current "$STATE" "$path"
  fm_wake_delivery_snapshot main > "$manifest"
  jq -es 'length==1 and (.[0].body|contains("CURRENT-UPDATE") and contains("[key=format]") and (contains("OLD-PROGRESS")|not))' "$manifest" >/dev/null ||
    fail 'fresh update or open decision lost after classification'
  fm_wake_delivery_retire main "$manifest" "$manifest" verified_replay

  seen=$(fm_wake_signal_seen_path "$STATE" "$path")
  mv "$seen" "$FM_HOME/saved-marker"
  cp "$path" "$FM_HOME/old-file"
  for mode in missing invalid rotated truncated; do
    case "$mode" in
      invalid) printf 'invalid\n' > "$seen" ;;
      rotated) cp "$FM_HOME/saved-marker" "$seen"; mv "$path" "$FM_HOME/rotated"; cp "$FM_HOME/old-file" "$path" ;;
      truncated) fm_wake_status_mark_current "$STATE" "$path"; printf 'working: OLD-PROGRESS\n' > "$path" ;;
    esac
    printf 'working: NEW-%s ✅\n' "$mode" >> "$path"
    fm_wake_append signal item.status "signal $mode"
    fm_wake_delivery_snapshot main > "$manifest"
    jq -es --arg event "NEW-$mode" 'length==1 and (.[0].body|contains($event) and (contains("OLD-PROGRESS")|not) and utf8bytelength < 4096)' "$manifest" >/dev/null ||
      fail "$mode marker did not preserve just the current update"
    fm_wake_delivery_retire main "$manifest" "$manifest" verified_replay
  done

  # A pre-upgrade snapshot remains authoritative for its byte-exact identity.
  python3 - "$queue" <<'PY'
from pathlib import Path
import sys
Path(sys.argv[1]).write_text("123\t98\tsignal\titem.status\told snapshot\t" + "old🙂" * 15000 + "\n")
PY
  cp "$queue" "$before"
  fm_wake_delivery_snapshot main > "$manifest"
  cmp -s "$before" "$queue" || fail 'snapshot rewrote a pending row'
  jq -es 'length==1 and (.[0].body | utf8bytelength < 4096 and contains("state/item.status"))' "$manifest" >/dev/null ||
    fail 'pre-upgrade snapshot flooded a native message'
  # A partial pre-upgrade attempt must not pin another 48 KiB of history.
  # Its complete authentic receipt can still arrive after an upgrade.
  python3 - "$ROOT/bin/fm-claude-wake-ack.py" "$manifest" "$queue" "$FM_HOME" <<'PY'
import hashlib
import json
from pathlib import Path
import subprocess
import sys

helper, current, queue, root = map(Path, sys.argv[1:])
row = queue.read_bytes()
digest = hashlib.sha256(b"fm-wake-delivery-v1\0main\0" + bytes(queue.resolve()) + b"\0" + row).hexdigest()
prior = dict(sequence="98", row_sha256=digest, body=row.decode())
(root / "old-offer").write_text(json.dumps(prior) + "\n")
assert json.loads(current.read_text())["row_sha256"] != digest
stream = root / "upgrade.jsonl"
stream.touch()
st = stream.stat()
progress = dict(row=["98", digest, hashlib.sha256(row).hexdigest()], offset=48000)
header = dict(session="upgrade", cursor=[st.st_dev, st.st_ino, 0], progress=progress)
(root / "previous").write_text(json.dumps(header) + "\n" + json.dumps(prior) + "\n")
hook = dict(hook_event_name="Stop", session_id="upgrade", transcript_path=str(stream))
output = subprocess.check_output([sys.executable, "-B", helper, "prepare", "upgrade", "7",
                                  root / "attempt", current, "--previous", root / "previous"],
                                 input=json.dumps(hook).encode())
assert b"state/item.status" in output and len(output) < 4096
PY
  fm_wake_delivery_retire main "$FM_HOME/old-offer" "$FM_HOME/old-offer" verified_replay
  [ ! -s "$queue" ] || fail 'an outstanding complete receipt stopped working across the upgrade'
  cp "$before" "$queue"
  printf '123\t98\tsignal\titem.status\told snapshot\tother\n' > "$queue"
  fm_wake_delivery_retire main "$manifest" "$manifest" verified_replay
  [ -s "$queue" ] || fail 'a receipt retired a replacement with the same sequence'
  cp "$before" "$queue"
  fm_wake_delivery_retire main "$manifest" "$manifest" verified_replay
  [ ! -s "$queue" ] || fail 'a verified bounded snapshot was not acknowledged'
  pass 'native and manual status wakes keep history out while preserving current work and receipt identity'
)

case "${FM_TEST_ONLY:-}" in
  status-replay) test_status_signals_do_not_rewind; exit ;;
  operator-focus) test_operator_focus_and_held_delivery; exit ;;
  native-receipt) test_native_delivery_receipt; exit ;;
  wake-clock) test_shared_eligibility_and_clocks_after_upgrade; exit ;;
  relay-purge) test_native_snapshot_purges_after_relay_acknowledgement; exit ;;
esac

test_status_signals_do_not_rewind
test_operator_focus_and_held_delivery
test_shared_eligibility_and_clocks_after_upgrade

test_mixed_baseline
test_scoped_mixed
test_identity_actor_and_failed_presentation
test_primary_without_receiver_can_use_fallback
test_hook_owner_refuses_manual_ack
test_native_delivery_receipt
test_native_snapshot_purges_after_relay_acknowledgement
test_receipt_retires_row_settled_after_offer
test_remote_receipt_retires_only_its_queue_row
