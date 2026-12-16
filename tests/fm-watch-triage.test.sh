#!/usr/bin/env bash
# shellcheck disable=SC2030,SC2031
# Source-only watcher cases intentionally isolate each home in a subshell.
# tests/fm-watch-triage.test.sh - shared status classification, actionable
# delivery, fleet-wide informational budgets, and real watcher incident replays.
# Raw turn ends and healthy pane observations never establish an action by
# themselves; explicit results/questions and operational failures still do.
set -u

# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"
# These cases age worker records on purpose to reach pane triage. The active-work
# deadline is tested in fm-watch-recovery-loop; here it would wake first.
export FM_WORK_DEADLINE_SECONDS="${FM_WORK_DEADLINE_SECONDS:-999999999}"

TMP_ROOT=$(fm_test_tmproot fm-watch-triage-tests)

# --- pure classifier predicates (fm-classify-lib.sh) ------------------------

test_status_span_actionable_classifier() {
  local dir state offset
  dir=$(make_case classify-signal); state="$dir/state"
  printf 'working: step 1\nworking: step 2\n' > "$state/a.status"
  status_span_has_actionable "$state/a.status" 0 && fail "benign working: span classified actionable"
  printf 'working: x\nneeds-decision: pick A or B\n' > "$state/b.status"
  status_span_has_actionable "$state/b.status" 0 || fail "captain-relevant span classified benign"
  # A failure and a merge result are captain-relevant and must always wake.
  printf 'failed: build broke on main\n' > "$state/d.status"
  status_span_has_actionable "$state/d.status" 0 || fail "a failed: line was not actionable"
  printf 'merged\n' > "$state/e.status"
  status_span_has_actionable "$state/e.status" 0 || fail "a legacy merged line was not actionable"
  # An offset past the whole log has nothing left to classify: an event already
  # classified must not re-fire on the next append.
  offset=$(size_of "$state/b.status")
  status_span_has_actionable "$state/b.status" "$offset" \
    && fail "an already-classified needs-decision re-fired from its own end offset"
  printf 'working: tidying up\n' >> "$state/b.status"
  status_span_has_actionable "$state/b.status" "$offset" \
    && fail "a routine append after a classified decision was classified actionable"
  # An unusable offset (absent, malformed, or past a truncated log) reads the
  # whole file rather than losing the events it cannot account for.
  status_span_has_actionable "$state/b.status" "" || fail "an empty offset did not read the whole log"
  status_span_has_actionable "$state/b.status" "not-a-number" || fail "a malformed offset did not read the whole log"
  status_span_has_actionable "$state/b.status" 99999 || fail "an offset past the log did not read the whole log"
  pass "status_span_has_actionable: benign absorbed, captain events surfaced, classified events not re-fired"
}

# The reported bug, at the classifier: an actionable event followed by a ROUTINE
# append must stay actionable, and must be reported as ITSELF rather than as the
# routine line that happens to sit last.
test_status_span_survives_a_later_routine_append() {
  local dir state event
  dir=$(make_case classify-masked); state="$dir/state"
  printf 'working: setup\nneeds-decision: pick A or B\nworking: still tidying the branch\n' \
    > "$state/mask.status"
  status_span_has_actionable "$state/mask.status" 0 \
    || fail "a needs-decision hidden behind a later working: line was classified routine"
  event=$(status_span_first_actionable "$state/mask.status" 0)
  [ "$event" = "needs-decision: pick A or B" ] \
    || fail "the span reported '$event' instead of the decision it found"
  # The captain-reported shape: a finished release/install reported as done and
  # then followed by routine cleanup chatter must still reach the captain.
  printf 'working: publishing\ndone: release 1.4.0 published and installed\nworking: cleaning the build dir\nnote: cache pruned\n' \
    > "$state/release.status"
  status_span_has_actionable "$state/release.status" 0 \
    || fail "a done: completion hidden behind later routine appends was classified routine"
  event=$(status_span_first_actionable "$state/release.status" 0)
  [ "$event" = "done: release 1.4.0 published and installed" ] \
    || fail "the span reported '$event' instead of the completion it found"
  # A blocker is the away-mode shape of the same masking.
  printf 'blocked: cannot reach the release host\npaused: waiting for release access\n' \
    > "$state/blocked.status"
  status_span_has_actionable "$state/blocked.status" 0 \
    || fail "a blocked: event hidden behind a current wait was classified routine"
  status_span_requires_immediate_action "$state/mask.status" 0 && fail "ordinary question was immediate"
  status_span_requires_immediate_action "$state/release.status" 0 && fail "ordinary completion was immediate"
  status_span_requires_immediate_action "$state/blocked.status" 0 || fail "buried blocker lost its urgency"
  printf 'blocked [key=access]: unavailable\nresolved [key=access]: access restored\n' > "$state/closed-block.status"
  status_span_requires_immediate_action "$state/closed-block.status" 0 && fail "resolved blocker stayed urgent"
  pass "an actionable event survives routine appends; only its current blocking state requires immediate delivery"
}

# Closure is the one thing that may retire an event inside a span, and only
# through status_open_decisions' own open/closed rule.
test_status_span_respects_decision_closure() {
  local dir state event open
  dir=$(make_case classify-closure); state="$dir/state"
  printf 'needs-decision [key=api]: pick A or B\nresolved [key=api]: took A\n' > "$state/closed.status"
  status_span_has_actionable "$state/closed.status" 0 \
    && fail "a decision the same span already closed was still classified actionable"
  # Reopening the SAME key after a close must survive: the close belongs to the
  # earlier opening, not to the one that came after it.
  printf 'needs-decision [key=api]: pick A or B\nresolved [key=api]: took A\nneeds-decision: [key=api] pick A or B\n' \
    > "$state/reopened.status"
  event=$(status_span_first_actionable "$state/reopened.status" 0) \
    || fail "a decision reopened under a key that was closed earlier was classified routine"
  [ "$event" = "needs-decision: [key=api] pick A or B" ] \
    || fail "the reopened key surfaced its closed opening instead of the live reopening: $event"
  # A terminal event is never retired by a later closure line.
  printf 'failed: build broke on main\nresolved [key=api]: unrelated\n' > "$state/term.status"
  status_span_has_actionable "$state/term.status" 0 \
    || fail "a failed: event was retired by an unrelated closure"
  # A live decision must survive a NEWER closure that belongs to another key.
  printf 'needs-decision [key=api]: pick A or B\nneeds-decision [key=db]: pick a store\nresolved [key=db]: took sqlite\n' \
    > "$state/two.status"
  event=$(status_span_first_actionable "$state/two.status" 0) \
    || fail "a still-open decision was retired by a newer closure under another key"
  [ "$event" = "needs-decision [key=api]: pick A or B" ] \
    || fail "the span reported '$event' instead of the decision still open"
  printf 'needs-decision [key=pending-reply-x]: unrelated request\nworking: awaiting reconciliation\n' \
    > "$state/rejected-reserved.status"
  event=$(status_span_first_actionable "$state/rejected-reserved.status" 0) \
    || fail "a rejected reserved-key request was silently dropped"
  [ "$event" = "reconciliation-required: needs-decision [key=pending-reply-x]: unrelated request" ] \
    || fail "a rejected reserved-key request was not labeled for reconciliation: $event"
  open=$(status_open_decisions "$state/rejected-reserved.status")
  [ -z "$open" ] \
    || fail "span classification treated a rejected reserved-key request as an open decision: $open"
  pass "span classification retires closed decisions and surfaces rejected transitions for reconciliation"
}

# The same closure rule, classified from a nonzero offset: only the appended span
# is folded, so an opening's liveness is decided by the lines after it.
test_status_span_closure_from_an_offset() {
  local dir state f offset event
  dir=$(make_case classify-closure-offset); state="$dir/state"; f="$state/offset.status"
  printf 'needs-decision [key=api]: pick A or B\nworking: prototyping both\n' > "$f"
  offset=$(size_of "$f")
  printf 'resolved [key=api]: took A\nworking: shipping A\n' >> "$f"
  status_span_has_actionable "$f" "$offset" \
    && fail "a close appended for a decision opened before the span was classified actionable"
  offset=$(size_of "$f")
  printf 'needs-decision [key=db]: pick a store\nresolved [key=db]: took sqlite\nneeds-decision [key=api]: revisit A or B\nworking: waiting\n' >> "$f"
  event=$(status_span_first_actionable "$f" "$offset") \
    || fail "a decision reopened inside a span from an offset was classified routine"
  [ "$event" = "needs-decision [key=api]: revisit A or B" ] \
    || fail "classifying from an offset reported '$event' instead of the one decision still open"
  pass "span classification from an offset keeps closed decisions closed and live ones live"
}

test_malformed_seen_signature_reads_the_whole_log() {
  local dir state f marker offset
  dir=$(make_case malformed-seen); state="$dir/state"; f="$state/task.status"
  printf 'needs-decision: choose the release target\nworking: cleanup\n' > "$f"
  marker="$state/.seen-task_status"
  printf '40' > "$marker"
  offset=$(bash -c '. "$1"; fm_wake_signal_seen_size "$2" "$3"' _ \
    "$ROOT/bin/fm-wake-lib.sh" "$state" "$f")
  [ "$offset" = 0 ] \
    || fail "a digits-only malformed seen signature was accepted as an offset"
  status_span_has_actionable "$f" "$offset" \
    || fail "a malformed seen signature skipped the actionable start of the log"
  pass "a malformed seen signature causes the whole status log to be classified"
}

test_stale_is_terminal_classifier() {
  local dir state
  dir=$(make_case classify-stale); state="$dir/state"
  printf 'done: ready in branch fm/x\n' > "$state/term.status"
  stale_is_terminal "sess:fm-term" "$state" || fail "terminal stale status not classified terminal"
  fm_write_meta "$state/herdr-term.meta" "window=default:w1:p2" "backend=herdr"
  printf 'done: ready in branch fm/herdr\n' > "$state/herdr-term.status"
  stale_is_terminal "default:w1:p2" "$state" || fail "terminal herdr stale status not resolved through metadata"
  printf 'working: compiling\n' > "$state/nonterm.status"
  stale_is_terminal "sess:fm-nonterm" "$state" && fail "non-terminal stale classified terminal"
  printf 'paused: waiting on upstream PR #123 to land\nOnce it is merged I will rebase and continue.\n' > "$state/prose-pause.status"
  stale_is_terminal "sess:fm-prose-pause" "$state" && fail "prose mentioning a legacy token escalated a multi-line pause as terminal"
  status_is_paused_or_captain_held "$(last_status_line "$state/prose-pause.status")" \
    || fail "prose mentioning a legacy token hid a multi-line pause from the wait cadence"
  stale_is_terminal "sess:fm-missing" "$state" && fail "stale with no status classified terminal"
  pass "stale_is_terminal: terminal status surfaces, non-terminal and no-status are benign"
}

test_classifier_primitives() {
  local dir state open activity
  dir=$(make_case classify-primitives); state="$dir/state"
  printf 'working: a\n\ndone: b\n\n' > "$state/x.status"
  [ "$(last_status_line "$state/x.status")" = "done: b" ] || fail "last_status_line did not return the last non-blank line"
  printf 'paused [corr=aaaa1111bbbb2222]: waiting for release\nMore detail: still waiting.\n\n' > "$state/x.status"
  [ "$(last_status_line "$state/x.status")" = 'paused [corr=aaaa1111bbbb2222]: waiting for release' ] \
    || fail "continuation prose hid the last declared status verb"
  printf 'merged\n\n' > "$state/x.status"
  [ "$(last_status_line "$state/x.status")" = merged ] || fail "legacy free-text status was lost"
  status_is_captain_relevant "done: b" || fail "done: not recognized as captain-relevant"
  status_is_captain_relevant "needs-decision [key=q1]: b" || fail "keyed needs-decision not recognized as captain-relevant"
  status_is_captain_relevant "working: b" && fail "working: wrongly recognized as captain-relevant"
  # Incident regression: free-text "merged" inside a nonterminal working: line must
  # not become captain-relevant (AFK false-terminal path).
  status_is_captain_relevant \
    "working: stage 2 setup complete on PR #74 exact source branch rebased onto merged #76; task dates preserved" \
    && fail "working: ... merged #N wrongly recognized as captain-relevant"
  status_is_captain_relevant "working: rebased onto predecessor #76" \
    && fail "working: predecessor prose wrongly recognized as captain-relevant"
  status_is_captain_relevant "working: PR ready checks green merged ready in branch" \
    && fail "working: free-text tokens wrongly recognized as captain-relevant"
  status_is_captain_relevant "done: PR https://x/pull/76 checks green" \
    || fail "genuine done: checks green not captain-relevant"
  status_is_terminal_verb "done: PR https://x/pull/76 checks green" \
    || fail "done: not a terminal verb"
  status_is_terminal_verb "working: rebased onto merged #76" \
    && fail "working: wrongly classed as terminal verb"
  status_is_captain_relevant "merged" || fail "legacy bare merged free-text not captain-relevant"
  status_is_captain_relevant "PR ready https://x/pull/2" \
    || fail "legacy bare PR ready free-text not captain-relevant"
  [ "$(window_to_task "sess:fm-fix-login-k3")" = "fix-login-k3" ] || fail "window_to_task did not strip session+fm- prefix"
  fm_write_meta "$state/herdr-task.meta" "window=default:w1:p2" "backend=herdr"
  [ "$(window_to_task "default:w1:p2" "$state")" = "herdr-task" ] || fail "window_to_task did not resolve opaque backend target through metadata"
  FM_CAPTAIN_RE='custom-verb:' status_is_captain_relevant "custom-verb: x" || fail "FM_CAPTAIN_RE override not honored"
  FM_CAPTAIN_RE='custom-verb:' status_is_captain_relevant "done: x" && fail "FM_CAPTAIN_RE override did not replace the default verb set"
  FM_CAPTAIN_RE='merged|custom-verb:' status_is_captain_relevant "working: rebased onto merged #76" \
    && fail "FM_CAPTAIN_RE override bypassed working: suppression"
  FM_CAPTAIN_RE='checks green|custom-verb:' status_is_captain_relevant "paused: checks green pending approval" \
    && fail "FM_CAPTAIN_RE override bypassed paused: suppression"
  FM_CAPTAIN_RE='custom-verb:' status_is_captain_relevant "custom-verb: x" \
    || fail "nonterminal suppression weakened custom bare-line behavior"
  printf 'needs-decision: should docs mention [key=prose]?\nneeds-decision [key=q1]: real choice\nresolved: docs still mention [key=q1]\nneeds-decision [key=bad key]: malformed\n' > "$state/keys.status"
  open=$(status_open_decisions "$state/keys.status")
  printf '%s' "$open" | grep -F $'q1\t' >/dev/null \
    || fail "a key token in resolved note prose closed the keyed decision"
  printf '%s' "$open" | grep -F $'prose\t' >/dev/null \
    && fail "a key token in note prose changed the decision key"
  printf '%s' "$open" | grep -F $'bad key\t' >/dev/null \
    && fail "an invalid key slug entered the open-decision set"
  cat > "$state/activity.status" <<'EOF'
working [key=phase7]: Phase 7 started
working [key=phase6]: Phase 6 started
working [key=legal]: reviewing legal dependency
done [key=phase6]: Phase 6 completed
resolved [key=phase7]: Phase 7 completed and moved to Done
paused [key=legal]: awaiting external counsel
resolved [key=legal]: legal item returned to the queue
working [key=phase8]: Phase 8 started
EOF
  activity=$(status_open_activities "$state/activity.status")
  printf '%s' "$activity" | grep -F $'phase8\tworking\tPhase 8 started' >/dev/null \
    || fail "the current keyed working phase was not retained"
  printf '%s' "$activity" | grep -F $'phase7\t' >/dev/null \
    && fail "a keyed resolved event did not close the older working phase"
  printf '%s' "$activity" | grep -F $'phase6\t' >/dev/null \
    && fail "a same-key terminal event did not supersede the older working phase"
  printf '%s' "$activity" | grep -F $'legal\t' >/dev/null \
    && fail "a keyed resolved event did not close the declared pause"
  printf 'working: legacy start\ndone: legacy completion\n' > "$state/legacy-activity.status"
  [ -z "$(status_open_activities "$state/legacy-activity.status")" ] \
    || fail "a legacy terminal event did not supersede the default working phase"
  pass "classifier primitives: keyed decisions and activity phases, captain relevance, window-to-task, and overrides"
}

# An unknown status prefix, and a known verb whose correlation token did not
# parse, must reach the supervisor as that line. Recognized verbs stay on their
# existing classification, and continuation prose must not become a prefix.
test_unrecognized_status_prefix_is_visible() {
  local dir state event continuation
  dir=$(make_case unrecognized-prefix); state="$dir/state"
  printf 'working: still on it\nparked: waiting for upstream\n' > "$state/parked.status"
  [ "$(last_status_line "$state/parked.status")" = 'parked: waiting for upstream' ] \
    || fail "parked: stayed behind the earlier working line"
  event=$(status_span_first_actionable "$state/parked.status" 0) \
    || fail "parked: produced no supervisor event"
  [ "$event" = 'parked: waiting for upstream' ] || fail "parked: was rewritten to '$event'"
  status_is_paused "$event" && fail "parked: was classified as a pause"
  status_is_terminal_verb "$event" && fail "parked: was classified as terminal"

  printf 'working: still on it\nholding: for review\n' > "$state/holding.status"
  [ "$(last_status_line "$state/holding.status")" = 'holding: for review' ] \
    || fail "holding: stayed behind the earlier working line"
  event=$(status_span_first_actionable "$state/holding.status" 0) \
    || fail "holding: produced no supervisor event"
  [ "$event" = 'holding: for review' ] || fail "holding: was rewritten to '$event'"

  printf 'working: still on it\ndone corr=deadbeef: shipped\n' > "$state/bad-token.status"
  [ "$(last_status_line "$state/bad-token.status")" = 'done corr=deadbeef: shipped' ] \
    || fail "a mismatched correlation token stayed behind the earlier working line"
  event=$(status_span_first_actionable "$state/bad-token.status" 0) \
    || fail "a mismatched correlation token produced no supervisor event"
  [ "$event" = 'done corr=deadbeef: shipped' ] || fail "mismatched token was rewritten to '$event'"
  status_is_terminal_verb "$event" && fail "a mismatched done token became a terminal verb"
  printf 'working [at=1]: still on it\nparked [at=17:00]: waiting upstream\n' > "$state/stamped-parked.status"
  [ "$(last_status_line "$state/stamped-parked.status")" = 'parked [at=17:00]: waiting upstream' ] \
    || fail "a readable stamp hid parked: behind the earlier working line"
  event=$(status_span_first_actionable "$state/stamped-parked.status" 0) \
    || fail "a readable-stamped parked: produced no supervisor event"
  [ "$event" = 'parked [at=17:00]: waiting upstream' ] || fail "stamped parked: was rewritten to '$event'"
  printf 'working [at=1]: still on it\ndone corr=deadbeef [at=17:00]: shipped\n' > "$state/stamped-bad-token.status"
  [ "$(last_status_line "$state/stamped-bad-token.status")" = 'done corr=deadbeef [at=17:00]: shipped' ] \
    || fail "a readable stamp hid a mismatched correlation token behind the earlier working line"
  event=$(status_span_first_actionable "$state/stamped-bad-token.status" 0) \
    || fail "a readable-stamped mismatched token produced no supervisor event"
  status_is_terminal_verb "$event" && fail "a readable-stamped mismatched done token became a terminal verb"
  printf 'working [at=17:00]: still on it\n' > "$state/stamped-working.status"
  status_span_has_actionable "$state/stamped-working.status" 0 \
    && fail "a readable-stamped working: became a supervisor event"
  printf 'needs-decision [key=kept]: a real decision\ndone corr=deadbeef: shipped\n' > "$state/bad-close.status"
  printf '%s' "$(status_open_decisions "$state/bad-close.status")" | grep -F $'kept\t' >/dev/null \
    || fail "a mismatched done token closed a real decision"

  printf 'needs-decision corr=: choose A or B\n' > "$state/missing-token.status"
  event=$(status_span_first_actionable "$state/missing-token.status" 0) \
    || fail "a missing correlation token produced no supervisor event"
  [ "$event" = 'needs-decision corr=: choose A or B' ] || fail "missing token was rewritten to '$event'"
  [ -z "$(status_open_decisions "$state/missing-token.status")" ] \
    || fail "a missing correlation token opened a decision"

  printf 'corr=deadbeef needs-decision [key=ahead]: token first\n' > "$state/token-first.status"
  event=$(status_span_first_actionable "$state/token-first.status" 0) \
    || fail "a token-first line produced no supervisor event"
  [ "$event" = 'corr=deadbeef needs-decision [key=ahead]: token first' ] \
    || fail "token-first line was rewritten to '$event'"
  [ -z "$(status_open_decisions "$state/token-first.status")" ] \
    || fail "a token-first line opened a decision"

  printf 'working: still on it\n' > "$state/working.status"
  status_span_has_actionable "$state/working.status" 0 \
    && fail "working: became a supervisor event"
  printf 'paused: waiting on the upstream release\nMore detail: still waiting.\n' > "$state/prose.status"
  [ "$(last_status_line "$state/prose.status")" = 'paused: waiting on the upstream release' ] \
    || fail "continuation prose hid the paused declaration"
  status_is_paused "$(last_status_line "$state/prose.status")" \
    || fail "continuation prose cleared the pause classification"
  status_span_has_actionable "$state/prose.status" 0 \
    && fail "a paused declaration or its continuation became a stale event"
  for continuation in 'https://github.com/o/r/pull/12' 'Reason: upstream is slow' \
    'Note: see above' 'e.g.: the release notes' '10:30 retry scheduled'; do
    printf 'paused: waiting on the upstream release\n%s\n' "$continuation" > "$state/paused-cont.status"
    [ "$(last_status_line "$state/paused-cont.status")" = 'paused: waiting on the upstream release' ] \
      || fail "continuation '$continuation' hid the paused declaration"
    status_is_paused "$(last_status_line "$state/paused-cont.status")" \
      || fail "continuation '$continuation' cleared the pause classification"
    status_span_has_actionable "$state/paused-cont.status" 0 \
      && fail "continuation '$continuation' after paused: became a stale event"
    printf 'working: opened PR\n%s\n' "$continuation" > "$state/working-cont.status"
    [ "$(last_status_line "$state/working-cont.status")" = 'working: opened PR' ] \
      || fail "continuation '$continuation' hid the working declaration"
    status_span_has_actionable "$state/working-cont.status" 0 \
      && fail "continuation '$continuation' after working: became a supervisor event"
  done
  printf 'done: shipped\n' > "$state/done.status"
  event=$(status_span_first_actionable "$state/done.status" 0) \
    || fail "done: stopped reaching the supervisor"
  [ "$event" = 'done: shipped' ] || fail "done: was rewritten to '$event'"
  status_is_terminal_verb "$event" || fail "done: stopped being terminal"
  printf 'note: for the record\n' > "$state/note.status"
  status_span_has_actionable "$state/note.status" 0 \
    && fail "note: became a supervisor event"
  status_is_captain_relevant 'merged' || fail "legacy merged free-text stopped being captain-relevant"

  (
    export FM_CLASSIFY_PAUSED_VERB=holding
    printf 'holding: for the upstream release\n' > "$state/renamed-pause.status"
    status_is_paused "$(last_status_line "$state/renamed-pause.status")" \
      || fail "an overridden pause verb was treated as unrecognized"
    status_span_has_actionable "$state/renamed-pause.status" 0 \
      && fail "an overridden pause verb became a supervisor event"
    return 0
  ) || fail "an overridden pause verb was treated as unrecognized"

  pass "unrecognized status prefixes are visible and recognized prefixes are unchanged"
}

# crew_is_provably_working: the absorb-only-when-provably-working predicate. It is
# benign (absorb) ONLY when fm-crew-state.sh reports the crew as working from an
# actively-running pipeline step (source run-step) or a busy pane (source pane);
# everything else - a stale working: status-log line, a finished/parked/failed run,
# an unknown/torn-down crew, or an empty id - is NOT provable, so it surfaces. The
# fake fm-crew-state.sh (FM_CREW_STATE_BIN) returns a canned verdict per case.
test_crew_is_provably_working_classifier() {
  local dir fakebin
  dir=$(make_case provably-working); fakebin="$dir/fakebin"
  # Point the predicate at this case's hermetic fake and drive its verdict per case.
  # export marks the var for the fake subprocess; it is unset again at the end so it
  # cannot leak into a later test (every behavioral test sets its own verdict anyway).
  export FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh"
  export FM_FAKE_CREW_STATE
  FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  crew_is_provably_working a || fail "active run-step not treated as provably working"
  FM_FAKE_CREW_STATE='state: working · source: pane · harness busy'
  crew_is_provably_working a || fail "busy pane not treated as provably working"
  FM_FAKE_CREW_STATE='state: working · source: status-log · working: compiling'
  ! crew_is_provably_working a || fail "stale status-log working: treated as provably working"
  FM_FAKE_CREW_STATE='state: done · source: run-step · checks green'
  ! crew_is_provably_working a || fail "finished run treated as provably working"
  FM_FAKE_CREW_STATE='state: parked · source: run-step · parked at review'
  ! crew_is_provably_working a || fail "parked run treated as provably working"
  FM_FAKE_CREW_STATE='state: failed · source: run-step · run failed'
  ! crew_is_provably_working a || fail "failed run treated as provably working"
  FM_FAKE_CREW_STATE='state: unknown · source: none · worktree gone'
  ! crew_is_provably_working a || fail "unknown crew treated as provably working"
  FM_FAKE_CREW_STATE='state: working · source: run-step · x'
  ! crew_is_provably_working "" || fail "empty id treated as provably working"
  unset FM_FAKE_CREW_STATE
  pass "crew_is_provably_working: only working+run-step/pane is provable; idle/finished/parked/failed/unknown surface"
}

# status_is_paused: the shared pause verb test both consumers read (so neither
# hardcodes the literal). Matches only the verb before the first colon, so a reason
# that merely mentions "paused" does not false-match, and a genuine blocker stays a
# blocker.
test_status_is_paused_classifier() {
  status_is_paused 'paused: holding for the upstream release' || fail "paused verb not recognized"
  status_is_paused '  paused:   waiting on a rate-limit reset' || fail "leading-space paused verb not recognized"
  status_is_paused 'blocked: the build is paused upstream' && fail "a blocked line mentioning paused false-matched"
  status_is_paused 'working: paused the animation loop' && fail "a working line mentioning paused false-matched"
  status_is_paused 'done: shipped' && fail "done classified as paused"
  status_is_paused '' && fail "empty line classified as paused"
  # A pause is deliberately NOT captain-relevant: it is a stop-nagging signal, not
  # work to keep surfacing.
  status_is_captain_relevant 'paused: holding for the upstream release' && fail "paused is captain-relevant (should not be)"
  status_is_paused_or_captain_held 'paused: holding for the upstream release' \
    || fail "declared pause not recognized by the bounded-idle classifier"
  status_is_paused_or_captain_held 'captain-held [key=route]: tracked by task-decision-route' \
    || fail "captain-held transfer not recognized by the bounded-idle classifier"
  status_is_paused_or_captain_held 'resolved [key=route]: captain answered' \
    && fail "resolved decision remained classed as captain-held"
  # The two declarations share one cadence but block on different humans, so the
  # combined predicate cannot be the only discriminator: a recheck has to know which
  # verb it is naming.
  status_is_captain_held 'captain-held [key=route]: tracked by task-decision-route' \
    || fail "captain-held verb not recognized"
  status_is_captain_held 'paused: holding for the upstream release' \
    && fail "a declared pause matched the captain-held verb"
  status_is_captain_held 'working: the captain-held backlog item is next' \
    && fail "a working line mentioning captain-held false-matched"
  status_is_captain_held '' && fail "empty line classified as captain-held"
  pass "status_is_paused: only the leading paused verb matches, paused is not captain-relevant, and the two declared-wait verbs stay separable"
}

# crew_absorb_class: the single fm-crew-state.sh read that returns BOTH absorb
# reasons - working (active run/busy pane), paused (declared external wait), or none
# (surface it) - so the watcher's stale path gets both for one bounded call.
# crew_is_paused delegates to it exactly as crew_is_provably_working does.
test_crew_absorb_class_classifier() {
  local dir fakebin
  dir=$(make_case absorb-class); fakebin="$dir/fakebin"
  export FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh"
  export FM_FAKE_CREW_STATE
  FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  [ "$(crew_absorb_class a)" = working ] || fail "active run-step not classed working"
  FM_FAKE_CREW_STATE='state: working · source: pane · harness busy'
  [ "$(crew_absorb_class a)" = working ] || fail "busy pane not classed working"
  FM_FAKE_CREW_STATE='state: paused · source: status-log · awaiting upstream'
  [ "$(crew_absorb_class a)" = paused ] || fail "declared pause not classed paused"
  crew_is_paused a || fail "crew_is_paused did not recognize a paused verdict"
  ! crew_is_provably_working a || fail "a paused crew was treated as provably working"
  FM_FAKE_CREW_STATE='state: working · source: status-log · working: compiling'
  [ "$(crew_absorb_class a)" = none ] || fail "stale working: status-log classed absorbable"
  FM_FAKE_CREW_STATE='state: unknown · source: none · worktree gone'
  [ "$(crew_absorb_class a)" = none ] || fail "unknown crew classed absorbable"
  ! crew_is_paused a || fail "unknown crew classed paused"
  [ "$(crew_absorb_class "")" = none ] || fail "empty id not classed none"
  unset FM_FAKE_CREW_STATE
  pass "crew_absorb_class: working/paused/none from one read; crew_is_paused and crew_is_provably_working agree"
}

# The wedge detector's third liveness input: writes inside the crew's own recorded
# worktree. Every negative outcome must report "no evidence" so the caller keeps
# its existing escalation schedule, and a supervisor-side git read (which touches
# .git, never tracked files) must not be able to fake a positive.
test_crew_worktree_written_since_classifier() {
  local dir state anchor wt home statedir_wt
  dir=$(make_case classify-worktree-writes); state="$dir/state"
  anchor="$state/anchor"; wt="$dir/wt"; home="$dir/mate-home"; statedir_wt="$dir/wt-with-state"
  mkdir -p "$wt/src" "$wt/.git/objects"
  printf 'old\n' > "$wt/src/existing.c"
  set_mtime "$(( $(date +%s) - 300 ))" "$wt/src/existing.c"
  : > "$anchor"
  set_mtime "$(( $(date +%s) - 120 ))" "$anchor"

  # No recorded worktree at all: absence of evidence, never a positive.
  printf 'window=test:fm-a\nkind=ship\n' > "$state/a.meta"
  ! crew_worktree_written_since a "$state" "$anchor" \
    || fail "a task with no recorded worktree reported write evidence"
  # Recorded but gone (torn down): still no evidence.
  printf 'window=test:fm-b\nkind=ship\nworktree=%s\n' "$dir/missing" > "$state/b.meta"
  ! crew_worktree_written_since b "$state" "$anchor" \
    || fail "a torn-down worktree reported write evidence"
  # Present, but nothing written since the anchor.
  printf 'window=test:fm-c\nkind=ship\nworktree=%s\n' "$wt" > "$state/c.meta"
  ! crew_worktree_written_since c "$state" "$anchor" \
    || fail "a quiet worktree reported write evidence"
  # A missing anchor cannot be compared against: no evidence.
  ! crew_worktree_written_since c "$state" "$state/absent-anchor" \
    || fail "a missing anchor reported write evidence"
  # Only .git churn (what firstmate's own read-only git commands touch): pruned.
  printf 'pack\n' > "$wt/.git/objects/fresh"
  printf 'ref\n' > "$wt/.git/index"
  ! crew_worktree_written_since c "$state" "$anchor" \
    || fail ".git churn alone reported write evidence (a supervisor read could fake liveness)"
  # A real file written after the anchor: positive evidence.
  printf 'new\n' > "$wt/src/new.c"
  crew_worktree_written_since c "$state" "$anchor" \
    || fail "a file written after the anchor was not reported as write evidence"
  # An empty id is never evidence.
  ! crew_worktree_written_since "" "$state" "$anchor" || fail "an empty id reported write evidence"

  # A secondmate records a provisioned firstmate home, not a code tree, and such a
  # home supervises itself: its own watcher beacon, pane hashes, and heartbeats keep
  # its state/ churning whether or not the mate produced anything.
  mkdir -p "$home/state"
  printf 'sm-classify-1\n' > "$home/.fm-secondmate-home"
  printf 'beat\n' > "$home/state/.last-watcher-beat"
  printf 'window=remote:sm\nkind=secondmate\nworktree=%s\n' "$home" > "$state/sm.meta"
  ! crew_worktree_written_since sm "$state" "$anchor" \
    || fail "a secondmate's own home supervision churn reported crew write evidence"
  # The home marker alone is enough, even when the record does not say secondmate.
  printf 'window=test:fm-sm2\nkind=ship\nworktree=%s\n' "$home" > "$state/sm2.meta"
  ! crew_worktree_written_since sm2 "$state" "$anchor" \
    || fail "a marked firstmate home reported crew write evidence"
  # But an ordinary worktree that merely holds a directory named state is real
  # work: only the home is excluded, never a source directory of that name.
  mkdir -p "$statedir_wt/state"
  printf 'machine\n' > "$statedir_wt/state/machine.go"
  printf 'window=test:fm-d\nkind=ship\nworktree=%s\n' "$statedir_wt" > "$state/d.meta"
  crew_worktree_written_since d "$state" "$anchor" \
    || fail "a source directory named state was hidden from the write probe"
  pass "crew_worktree_written_since: real writes are evidence; no worktree, no anchor, quiet trees, .git churn and a mate's own home are not"
}

# FM_WORKTREE_WRITE_PRUNE is a skip list, so clearing it skips nothing and is the
# obvious way to widen the probe to the whole depth-bounded tree. An empty list must
# therefore widen the walk rather than report no evidence at all, which would
# quietly cost the wedge detector its third liveness input on a home that cleared
# the knob to get more coverage, not less.
test_empty_write_prune_widens_the_probe() {
  local dir state anchor wt saved
  dir=$(make_case classify-empty-write-prune); state="$dir/state"
  anchor="$state/anchor"; wt="$dir/wt"
  mkdir -p "$wt/src" "$wt/.git"
  : > "$anchor"
  set_mtime "$(( $(date +%s) - 120 ))" "$anchor"
  printf 'window=test:fm-e\nkind=ship\nworktree=%s\n' "$wt" > "$state/e.meta"
  saved=$FM_WORKTREE_WRITE_PRUNE
  FM_WORKTREE_WRITE_PRUNE=''
  # A quiet tree is still no evidence, so the caller's schedule is untouched.
  ! crew_worktree_written_since e "$state" "$anchor" \
    || fail "an empty prune list reported write evidence for a quiet worktree"
  printf 'new\n' > "$wt/src/new.c"
  crew_worktree_written_since e "$state" "$anchor" \
    || fail "an empty prune list disabled the probe instead of widening it"
  # Widened means nothing is skipped, including what the default list prunes.
  set_mtime "$(( $(date +%s) - 900 ))" "$wt/src/new.c"
  printf 'pack\n' > "$wt/.git/index"
  crew_worktree_written_since e "$state" "$anchor" \
    || fail "an empty prune list still skipped a directory the default list prunes"
  # Restoring the default prunes .git again, so a supervisor's own read-only git
  # command still cannot fake liveness.
  FM_WORKTREE_WRITE_PRUNE=$saved
  ! crew_worktree_written_since e "$state" "$anchor" \
    || fail "the default prune list stopped keeping .git out of the probe"
  pass "an empty FM_WORKTREE_WRITE_PRUNE widens the probe to the whole depth-bounded tree instead of disabling it"
}

# The same widening, reached the way a home actually configures it: through the
# process ENVIRONMENT, not an in-process assignment made after the library was
# sourced. An empty exported value must survive as empty, because defaulting it with
# the colon form reads "explicitly cleared" as "never set" and hands the default skip
# list straight back to the one home that asked for a wider walk.
# shellcheck disable=SC2016 # single quotes are deliberate: the library path, state dir, and anchor expand inside the bash -c child, not here
test_empty_write_prune_from_the_environment_widens_the_probe() {
  local dir state anchor wt
  dir=$(make_case classify-empty-write-prune-env); state="$dir/state"
  anchor="$state/anchor"; wt="$dir/wt"
  mkdir -p "$wt/.git/objects"
  : > "$anchor"
  set_mtime "$(( $(date +%s) - 120 ))" "$anchor"
  printf 'window=test:fm-wenv\nkind=ship\nworktree=%s\n' "$wt" > "$state/wenv.meta"
  # The one thing written since the anchor sits exactly where the DEFAULT list prunes.
  printf 'pack\n' > "$wt/.git/objects/fresh"
  env -u FM_WORKTREE_WRITE_PRUNE \
    bash -c '. "$1"; crew_worktree_written_since wenv "$2" "$3"' _ \
    "$ROOT/bin/fm-classify-lib.sh" "$state" "$anchor" \
    && fail "the default skip list let .git churn count as write evidence"
  FM_WORKTREE_WRITE_PRUNE='' \
    bash -c '. "$1"; crew_worktree_written_since wenv "$2" "$3"' _ \
    "$ROOT/bin/fm-classify-lib.sh" "$state" "$anchor" \
    || fail "an empty FM_WORKTREE_WRITE_PRUNE in the environment fell back to the default skip list instead of widening the probe"
  pass "an empty FM_WORKTREE_WRITE_PRUNE exported into the environment prunes nothing, widening the probe"
}

# The probe's walk runs synchronously inside the poll that was about to escalate, so
# it must be wall-clock bounded: -xdev keeps it out of a nested mount, but a worktree
# root that is ITSELF on a hung mount would otherwise stall the very supervisor that
# exists to notice a wedge. A fake find that never returns in time stands in for that
# mount. Hitting the bound must read as NO evidence, exactly like every other
# negative outcome, so the caller's escalation schedule is untouched.
test_worktree_write_probe_is_wall_clock_bounded() {
  local dir state anchor wt slowbin fastbin started elapsed
  dir=$(make_case classify-write-probe-bound); state="$dir/state"
  anchor="$state/anchor"; wt="$dir/wt"; slowbin="$dir/slowbin"; fastbin="$dir/fastbin"
  mkdir -p "$wt/src" "$slowbin" "$fastbin"
  : > "$anchor"
  set_mtime "$(( $(date +%s) - 120 ))" "$anchor"
  printf 'window=test:fm-slow\nkind=ship\nworktree=%s\n' "$wt" > "$state/slow.meta"
  # Both stand-ins report the same hit; only one of them takes longer than the bound
  # to do it, so the prompt one shows what a positive outcome looks like and the
  # bounded assertion below cannot pass merely because the fake failed.
  cat > "$fastbin/find" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s\n' "$1/hit"
SH
  cat > "$slowbin/find" <<'SH'
#!/usr/bin/env bash
set -u
sleep 30
printf '%s\n' "$1/hit"
SH
  chmod +x "$fastbin/find" "$slowbin/find"
  PATH="$fastbin:$PATH" \
    bash -c '. "$1"; crew_worktree_written_since slow "$2" "$3"' _ \
    "$ROOT/bin/fm-classify-lib.sh" "$state" "$anchor" \
    || fail "a walk that reported a hit inside its bound was not read as write evidence"
  started=$(date +%s)
  PATH="$slowbin:$PATH" FM_WORKTREE_WRITE_TIMEOUT=1 \
    bash -c '. "$1"; crew_worktree_written_since slow "$2" "$3"' _ \
    "$ROOT/bin/fm-classify-lib.sh" "$state" "$anchor" \
    && fail "a walk that outlived its bound was reported as write evidence"
  elapsed=$(( $(date +%s) - started ))
  [ "$elapsed" -lt 10 ] \
    || fail "the worktree write probe was not wall-clock bounded: one walk held the caller for ${elapsed}s"
  pass "the worktree write probe is wall-clock bounded, and hitting the bound reads as no write evidence"
}

# signal_crew_provably_working: a no-verb "signal:" wake is benign ONLY when EVERY
# task it references is provably working; if any crew has stopped, or no task can be
# resolved, it surfaces. Files map to ids by stripping .status / .turn-ended.
test_signal_crew_provably_working_classifier() {
  local dir fakebin state
  dir=$(make_case signal-provably-working); fakebin="$dir/fakebin"; state="$dir/state"
  export FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh"
  export FM_FAKE_CREW_STATE_a='state: working · source: run-step · running'
  export FM_FAKE_CREW_STATE_b='state: done · source: run-step · run passed'
  signal_crew_provably_working "$state/a.status" "$state/a.turn-ended" \
    || fail "a single provably-working crew (status+turn-end) was not benign"
  ! signal_crew_provably_working "$state/a.status" "$state/b.turn-ended" \
    || fail "a coalesced batch including a stopped crew was treated as benign"
  ! signal_crew_provably_working "$state/b.turn-ended" \
    || fail "a stopped crew's bare turn-end was treated as benign"
  ! signal_crew_provably_working "$state/a.meta" \
    || fail "a non-signal file resolved to a benign verdict"
  ! signal_crew_provably_working \
    || fail "an empty signal file list was treated as benign"
  unset FM_FAKE_CREW_STATE_a FM_FAKE_CREW_STATE_b
  pass "signal_crew_provably_working: benign only when every referenced crew is provably working"
}

test_secondmate_status_routine_absorbed_routed_surfaced_classifier() {
  local dir fakebin state line
  dir=$(make_case secondmate-signal-classify); fakebin="$dir/fakebin"; state="$dir/state"
  export FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh"
  export FM_FAKE_CREW_STATE_sm='state: working · source: run-step · running'
  printf 'kind=secondmate\n' > "$state/sm.meta"
  # Unmarked routine progress from a PROVABLY working mate absorbs like any crew.
  printf 'working: step 2 of 5\npaused [at=1]: waiting on CI\n' > "$state/sm.status"
  signal_crew_provably_working "$state/sm.status" \
    || fail "a working secondmate's routine working/paused progress was not absorbed"
  signal_crew_provably_working "$state/sm.turn-ended" \
    || fail "a working secondmate's bare turn-end lost its ordinary absorb"
  # A terminal outcome surfaces even from a healthy mate: an unmarked resolved:
  # line self-closing a decision must still wake the primary.
  printf 'working: routine\nresolved: took A\n' > "$state/sm.status"
  ! signal_crew_provably_working "$state/sm.status" \
    || fail "a healthy secondmate's unmarked resolved: line was absorbed as routine progress"
  # Parent-directed content surfaces regardless of busy evidence: decisions,
  # blockers, terminal outcomes, notes, correlation-marked lines (both forms the
  # fleet writes), and any verb the classifier does not know.
  for line in 'needs-decision [key=k2]: pick one' 'blocked [key=k3]: need access' \
      'done [at=1]: shipped' 'failed [at=1]: broke' 'note: routed reply for the parent' \
      'resolved corr=0123456789abcdef [key=k4]: answered' \
      'working [corr=0123456789abcdef]: mirrored remote line' \
      'shrug: an unknown verb'; do
    printf 'working: routine\n%s\nworking: routine again\n' "$line" > "$state/sm.status"
    ! signal_crew_provably_working "$state/sm.status" \
      || fail "a busy secondmate's '$line' was absorbed as routine progress"
  done
  # Routine progress from a mate that is NOT provably working still surfaces.
  export FM_FAKE_CREW_STATE_sm='state: unknown · source: none · idle worker'
  printf 'working: step 3 of 5\n' > "$state/sm.status"
  ! signal_crew_provably_working "$state/sm.status" \
    || fail "an unproven secondmate's routine progress was absorbed"
  # An ordinary crewmate keeps the plain provably-working rule: the marker and
  # verb read is keyed on recorded kind, not on task naming or content guessing.
  export FM_FAKE_CREW_STATE_crew='state: working · source: run-step · running'
  printf 'kind=ship\n' > "$state/crew.meta"
  printf 'working: progress\n' > "$state/crew.status"
  signal_crew_provably_working "$state/crew.status" \
    || fail "the secondmate rule leaked onto an ordinary crewmate status"
  unset FM_FAKE_CREW_STATE_sm FM_FAKE_CREW_STATE_crew
  pass "a secondmate's unmarked routine progress absorbs when provably working; routed, terminal, note, marked, and unknown lines surface"
}

# --- benign wakes are absorbed ONLY when the crew is provably working ---------

test_provably_working_signal_absorbed() {
  local dir state fakebin out status_file pid
  dir=$(make_case provably-working-signal); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'working: compiling step 2\n' > "$status_file"
  # The crew's pipeline is in an actively-running step: positive evidence it is
  # still working, so a no-verb working: signal is absorbed (the original low-churn
  # case during a long validation).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "watcher exited for a working: signal whose crew is provably working (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "provably-working signal printed a wake reason: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "provably-working signal enqueued a durable wake record"
  [ -s "$state/.seen-task_status" ] || fail "provably-working signal did not advance its .seen-* suppressor"
  [ -e "$state/.last-watcher-beat" ] || fail "watcher beacon was not touched while absorbing"
  reap "$pid"
  pass "a no-verb signal whose crew is provably working is absorbed (no exit, no queue, suppressor advanced, beacon present)"
}



# --- a no-verb signal whose crew is NOT provably working SURFACES -------------
# This is the swallowed-finish fix: a crew that finished (or stopped and waits)
# reports its final turn-end with no captain-relevant status and no running
# pipeline, so the wake must surface instead of being absorbed.

# These cases exercise delivery after the ordinary shared interval, not its timing.
wait_for_due_delivery() {  # <state> <pid> <poll-limit>
  printf '%s\n' "$(( $(date +%s) - 3600 ))" > "$1/.last-info-summary"
  wait_for_exit "$2" "$3"
}

test_new_status_with_turnend_surfaces() {
  local dir state out pid verb verdict
  for verb in working needs-decision blocked 'done' failed paused; do
    dir=$(make_case "turnend-new-$verb"); state="$dir/state"; out="$dir/out"
    printf 'kind=ship\nharness=codex\n' > "$state/task.meta"
    printf 'working: old event\n' > "$state/task.status"
    prime_status_seen "$state" "$state/task.status"
    printf '%s: new event\n' "$verb" >> "$state/task.status"
    : > "$state/task.turn-ended"
    printf '%s\n' "$(( $(date +%s) - 3600 ))" > "$state/.last-info-summary"
    verdict='state: working · source: pane · harness busy'
    [ "$verb" != working ] || verdict='state: unknown'
    watch_bg "$state" "$dir/fakebin" "$out" env FM_FAKE_CREW_STATE="$verdict"
    pid=$!
    if [ "$verb" = paused ] || [ "$verb" = working ]; then
      wait_for_absorbed "$state" "$pid" 'absorbed benign signal:' \
        || { reap "$pid"; fail 'declared pause was not absorbed'; }
      [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail 'declared pause queued a wake'; }
      reap "$pid"
      continue
    fi
    # The real coalesced working event took 28s on the loaded host; this tests
    # delivery, with headroom for startup and durable publication, not a deadline.
    wait_for_exit "$pid" 600 || { reap "$pid"; fail "new $verb was swallowed: output=$(cat "$out") triage=$(cat "$state/.watch-triage.log" 2>/dev/null) queue=$(cat "$state/.wake-queue" 2>/dev/null)"; }
    grep -F "$state/task.status" "$state/.wake-queue" >/dev/null || fail "new $verb not queued"
  done
  pass 'new decisions and results survive a coalesced turn-end; progress and pauses stay informational'
}

# Fixed-input decision and signature regression. The real working -> idle ->
# wake -> ACK -> silent checkpoint flow is covered by recorrido's idle-wake-once.
# Source the watcher through its library guard; no poll loop or timing budgets.




# A worker can lose its panel without a final hook/status. Capture must not be
# a prerequisite for the backend's independent death proof, even with a busy seed.
test_endpoint_loss_without_capture_wakes_once() {
  local variant dir state out pid window
  for variant in missing dead unreadable; do
    dir=$(make_case "lost-panel-$variant"); state="$dir/state"; out="$dir/out"
    window=test:fm-lost
    printf 'window=%s\nkind=ship\nharness=claude\nbackend=tmux\n' "$window" > "$state/lost.meta"
    record_claude_busy "$state" lost
    FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
      watch_bg "$state" "$dir/fakebin" "$out" env \
        FM_FAKE_TMUX_WINDOWS="$([ "$variant" != missing ] && printf fm-lost || printf other)" \
        FM_FAKE_TMUX_CURRENT_COMMAND="$([ "$variant" = dead ] && printf zsh || true)" \
        FM_FAKE_TMUX_CAPTURE_COUNT_FILE="$dir/captures" FM_FAKE_TMUX_CAPTURE_FAIL_AFTER=0
    pid=$!
    if [ "$variant" = unreadable ]; then
      wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail 'unreadable endpoint was treated as dead'; }
      [ ! -s "$state/.wake-queue" ] || fail 'unreadable endpoint queued a death wake'
      reap "$pid"
      continue
    fi
    wait_for_exit "$pid" 300 || { reap "$pid"; fail "$variant endpoint was lost behind failed capture"; }
    grep -F "agent $variant" "$out" >/dev/null || fail "$variant death reason missing"
    [ ! -e "$dir/captures" ] || fail 'death proof still depended on capture'
    ack_stopped_cycle "$state" || fail 'could not acknowledge death wake'
    FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
      watch_bg "$state" "$dir/fakebin" "$out" env FM_WATCH_HANDLING_SUCCESSOR=1 \
        FM_FAKE_TMUX_WINDOWS="$([ "$variant" != missing ] && printf fm-lost || printf other)" \
        FM_FAKE_TMUX_CAPTURE_COUNT_FILE="$dir/captures" FM_FAKE_TMUX_CAPTURE_FAIL_AFTER=0
    pid=$!
    wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail 'same endpoint death woke twice'; }
    [ ! -s "$state/.wake-queue" ] || fail 'death wake queued again after acknowledgement'
    reap "$pid"
  done
  pass 'endpoint death wakes once before capture/busy gates; unreadable is not death'
}

# Missing notify delivery must not hide a positively verified idle turn. Process
# liveness can be unreadable independently of a valid lifecycle record.


# --- bare turn-end, unverifiable harness: pane churn is the third proof --------
# A harness whose semantic busy state has no verified source (codex) can never
# report working, so the two proofs above are unreachable for it and EVERY worker
# turn boundary woke firstmate. Pane content that changed since the previous poll
# is harness-independent positive evidence the crew is still executing - the same
# liveness input the stale backbone already trusts - so a bare turn-end from a
# churning pane is benign. The pane going quiet afterwards is still caught by that
# backbone, which is why this widens the proof rather than bounding the wake rate.

# The pane-churn turn-end absorb is opt-in per home, so every case that exercises
# it (whether it expects an absorb or one of the guards that must still surface)
# points the watcher at a case-local config dir holding the flag. A case that must
# NOT have it points at an empty one, so no developer's real config can leak in.
churn_config() {  # <dir> [off]
  local cfg="$1/config"
  mkdir -p "$cfg"
  [ "${2:-}" = off ] || : > "$cfg/turnend-churn-absorb"
  printf '%s\n' "$cfg"
}

# Wait until the watcher records an absorbed wake matching <needle> in its triage
# log. 1 if the watcher exits first (i.e. it surfaced the wake instead), which is
# exactly the unfixed behavior this case exists to catch. Polls the log rather
# than a poll cycle so the assertion lands inside the FIRST poll, long before an
# unchanging fixture pane could reach the stale backbone.
wait_for_absorbed() {  # <state> <pid> <needle>
  local state=$1 pid=$2 needle=$3 i=0
  while [ "$i" -lt 600 ]; do
    grep -Fq "$needle" "$state/.watch-triage.log" 2>/dev/null && return 0
    kill -0 "$pid" 2>/dev/null || return 1
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}







# Stock-bash regression: when every churned key already holds a fresh
# .churn-since-* marker (a second churning turn-end inside an already-open
# deferral window), the marker-creation loop expands an empty missing_keys and
# the cleanup expands an empty created_keys. Under `set -u`, bash 3.2 aborts the
# whole watcher on an empty "${arr[@]}" where newer bash no-ops, so the absorb
# must land without re-marking the window. The macos-stock-bash CI lane runs
# this case under real /bin/bash 3.2 via FM_TEST_ONLY.


# The safety half: the same unverifiable harness, the same fixture, but the pane
# has NOT changed since the previous poll. There is no positive evidence, so the
# wake must still surface - a stopped worker is exactly what the turn-end marker
# earns its keep detecting, and widening the proof must not cost that.




# A Codex pane can be recovery-grade alive while its busy state remains
# unverified. Its first stale sight must still wake for inspection. A new render
# after that handled wake is bounded only while the pane shows progress evidence
# (its own status log or task worktree written within FM_STALE_ESCALATE_SECS);
# without it every new hash keeps surfacing, so an animated wedge stays loud.








test_secondmate_turn_ended_churning_pane_absorbed() {
  local dir state fakebin out capture_file window key pid
  dir=$(make_case secondmate-turn-ended-churning); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-mate-churning"
  : > "$state/mate.turn-ended"
  printf 'window=%s\nkind=secondmate\nharness=claude\n' "$window" > "$state/mate.meta"
  printf 'working on the next routed item' > "$capture_file"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  printf '%s' "$(hash_text 'waiting for work')" > "$state/.hash-$key"
  printf '0\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_CONFIG_OVERRIDE="$(churn_config "$dir")" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=3 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_SECONDMATE_LIVENESS_SECS=99999999 \
    "$WATCH" > "$out" &
  pid=$!
  # The turn-end scan takes the secondmate's marker before pane triage sees it.
  wait_for_absorbed "$state" "$pid" "absorbed benign $state/mate.turn-ended (" \
    || { reap "$pid"; fail 'routine secondmate turn-end did not stay quiet'; }
  [ ! -s "$out" ] || { reap "$pid"; fail 'routine secondmate turn-end printed a wake'; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail 'routine secondmate turn-end queued a wake'; }
  [ ! -e "$state/.churn-since-$key" ] || { reap "$pid"; fail 'secondmate opened a churn deferral'; }
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "a routine secondmate turn-end stays quiet without a churn deferral"
}











# The opt-in half. Pane churn infers execution from rendered bytes rather than
# from a verdict the harness vouches for, so a home that has not asked for it must
# see exactly the pre-change triage: the same churning fixture that absorbs above
# surfaces here purely because the flag is absent.


# The bound. Churn and pane staleness read the same pane, so a pane that renders
# continuously (a clock, a spinner, a harness that leaves a background renderer
# alive after its agent yields) never reaches the staleness backbone's two
# identical hashes either. Without a bound on the churn absorb a worker that had
# genuinely stopped behind such a renderer would have no path left to surface at
# all, so an exhausted deferral window must surface and restart.












test_working_note_without_turnend_absorbed() {
  local dir state fakebin out status_file pid
  dir=$(make_case working-note-stopped); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'working: compiling step 2\n' > "$status_file"
  # Routine progress alone stays quiet even without execution proof.
  # An ordinary worker's turn-end, result or declared decision supplies the wake.
  export FM_FAKE_CREW_STATE='state: working · source: status-log · working: compiling step 2'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_absorbed "$state" "$pid" 'absorbed benign signal:' \
    || { reap "$pid"; fail 'routine working note was not classified quietly'; }
  [ ! -s "$out" ] || { reap "$pid"; fail 'routine working note printed a wake'; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail 'routine working note queued a wake'; }
  reap "$pid"
  [ -s "$state/.seen-task_status" ] || fail "absorbed working: note did not advance its .seen-* suppressor"
  pass "a routine working note without a turn-end stays quiet even when activity is unproven"
}

test_secondmate_status_note_surfaced_despite_busy_agent() {
  local dir state fakebin out drain_out pid
  dir=$(make_case secondmate-note-surfaced); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  printf 'kind=secondmate\n' > "$state/mate.meta"
  printf 'note: routed reply landed in the parent stream\n' > "$state/mate.status"
  printf '%s\n' "$(( $(date +%s) - 3600 ))" > "$state/.last-info-summary"
  # Busy evidence that absorbs routine progress must not absorb a secondmate's
  # parent-directed note: its status stream is the routed-reply channel.
  export FM_FAKE_CREW_STATE='state: working · source: run-step · running'
  FM_CONFIG_OVERRIDE="$(churn_config "$dir")" watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 600 || fail "watcher absorbed a busy secondmate's routed status note"
  grep -F "signal: $state/mate.status" "$out" >/dev/null \
    || fail "watcher did not print the surfaced secondmate note"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the surfaced note failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$state/mate.status" >/dev/null \
    || fail "surfaced secondmate note was not queued"
  pass "a secondmate's status note surfaces even while its own agent is busy"
}

test_secondmate_routine_progress_absorbed_then_note_surfaced() {
  local dir state fakebin out pid
  dir=$(make_case secondmate-routine-absorbed); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  printf 'kind=secondmate\n' > "$state/mate.meta"
  printf 'working: step 2 of 5\n' > "$state/mate.status"
  # A provably working mate's unmarked routine progress is absorbed exactly like
  # an ordinary crewmate's (no exit, no durable wake, suppressor advanced)...
  export FM_FAKE_CREW_STATE='state: working · source: run-step · running'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "watcher surfaced a busy secondmate's routine working: progress: $(cat "$out")"
  fi
  [ ! -s "$out" ] || { reap "$pid"; fail "routine secondmate progress printed a wake reason: $(cat "$out")"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "routine secondmate progress enqueued a durable wake"; }
  [ -s "$state/.seen-mate_status" ] || { reap "$pid"; fail "absorbed secondmate progress did not advance its .seen-* suppressor"; }
  # ...while a note: from the SAME still-busy mate surfaces on the next append.
  printf '%s\n' "$(( $(date +%s) - 3600 ))" > "$state/.last-info-summary"
  printf 'note: routed reply for the parent\n' >> "$state/mate.status"
  wait_for_exit "$pid" 600 || fail "watcher absorbed a busy secondmate's note after absorbing its routine progress"
  grep -F "signal: $state/mate.status" "$out" >/dev/null \
    || fail "watcher did not print the surfaced secondmate note"
  grep -F "$state/mate.status" "$state/.wake-queue" >/dev/null \
    || fail "surfaced secondmate note was not durably queued"
  pass "a busy secondmate's routine working: is absorbed while its later note: still surfaces"
}

test_secondmate_buried_block_wakes_despite_busy_agent() {
  local dir state fakebin out suffix pid
  for suffix in '' 'note: unrelated progress' 'resolved [key=other]: unrelated answer'; do
    dir=$(make_case "secondmate-buried-block-${#suffix}"); state="$dir/state"; fakebin="$dir/fakebin"
    out="$dir/watch.out"
    printf 'kind=secondmate\n' > "$state/mate.meta"
    printf 'blocked [key=access]: need release access\n%s\n' "$suffix" > "$state/mate.status"
    [ "$(status_line_verb "$(status_current_line "$state/mate.status" secondmate)")" = blocked ] \
      || fail "unrelated '$suffix' hid an open blocker from current-state resolution"
    export FM_FAKE_CREW_STATE='state: working · source: pane · harness busy'
    watch_bg "$state" "$fakebin" "$out"
    pid=$!
    wait_for_exit "$pid" 600 || fail "busy secondmate's blocker did not wake after '$suffix'"
    grep -F "signal: $state/mate.status" "$out" >/dev/null \
      || fail "busy secondmate's blocker was not surfaced"
    grep -F "$state/mate.status" "$state/.wake-queue" >/dev/null \
      || fail "busy secondmate's blocker was not durably queued"
  done
  pass "a secondmate blocker wakes despite busy evidence and later unrelated appends"
}

test_remote_secondmate_note_stays_with_its_recipient() (
  local dir note
  dir=$(make_case secondmate-addressed-note)
  export FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" FM_CONFIG_OVERRIDE="$dir/config"
  # shellcheck disable=SC1090 # Source the configured production watcher.
  . "$WATCH"
  printf 'kind=secondmate\n' > "$STATE/mate.meta"
  note='note [corr=0123456789abcdef]: [to=recipient] estimate after the next shift'
  printf '%s\n' "$note" > "$STATE/mate.status"
  signal_files_actionable "$STATE/mate.status" || fail 'a local direct append was hidden'
  printf 'remote_host=fixture-remote\n' >> "$STATE/mate.meta"
  ! signal_files_actionable "$STATE/mate.status" || fail 'a remote note with its own inbox route woke the primary'
  fm_wake_append check dependency-delivery:recipient 'check: could not deliver addressed status to recipient' ||
    fail 'could not record the delivery failure'
  main_has_eligible_queued_row || fail 'a true delivery failure lost its wake'
  printf 'note: routed reply for the parent\n' >> "$STATE/mate.status"
  signal_files_actionable "$STATE/mate.status" || fail 'a parent-facing note lost its wake'
  pass 'the remote importer owns an explicitly routed note and its delivery failure still wakes'
)

test_self_announced_close_does_not_rewake_but_next_note_does() {
  local dir state fakebin out status_file pid rc
  dir=$(make_case self-close-quiet); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'needs-decision [key=k1]: pick one\n' > "$status_file"
  prime_status_seen "$state" "$status_file" || fail "could not prime the announced baseline"
  # The home's own bookkeeping close, written through the guarded
  # self-announced append this home's answerers use.
  rc=0
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_wake_status_append_self_announced "$2" "$3" "resolved [key=k1]: answered: closed by this home"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state" "$status_file" || rc=$?
  [ "$rc" -eq 0 ] || fail "the bookkeeping close was not self-announced (rc=$rc)"
  export FM_FAKE_CREW_STATE='state: unknown · source: none · idle worker'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "the home's own bookkeeping close re-woke its own watcher: $(cat "$out")"
  fi
  [ ! -s "$out" ] || { reap "$pid"; fail "self-announced close printed a wake reason: $(cat "$out")"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "self-announced close enqueued a durable wake"; }
  # A later, different note on the SAME task still wakes: dedup is keyed on the
  # exact announced bytes, never on task identity.
  printf 'needs-decision [key=k2]: a genuinely new decision\n' >> "$status_file"
  wait_for_due_delivery "$state" "$pid" 600 || fail "a later different note after a self-announced close was swallowed"
  grep -F "signal: $status_file" "$out" >/dev/null \
    || fail "the later note did not surface as a signal"
  pass "a self-announced close never wakes its own home, and the next real note still does"
}

test_self_announced_close_after_open_decisions_fold_does_not_rewake() {
  local dir state fakebin out status_file pid rc
  dir=$(make_case self-close-after-fold); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'needs-decision [key=k1]: pick one\n' > "$status_file"
  # Session-start drain folds OPEN DECISIONS without writing a watcher seen
  # marker. That is the issue 4767 path: the supervisor then closes the listed
  # decision and must not get a signal wake of its own resolved line.
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    status_open_decisions_incremental "$2" >/dev/null
  ' _ "$ROOT/bin/fm-classify-lib.sh" "$status_file" \
    || fail "could not fold the open decision"
  rc=0
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_wake_status_append_self_announced "$2" "$3" "resolved [key=k1]: answered: closed after fold"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state" "$status_file" || rc=$?
  [ "$rc" -eq 0 ] || fail "the bookkeeping close after OPEN DECISIONS fold was not self-announced (rc=$rc)"
  export FM_FAKE_CREW_STATE='state: unknown · source: none · idle worker'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "a close after OPEN DECISIONS fold re-woke its own watcher: $(cat "$out")"
  fi
  [ ! -s "$out" ] || { reap "$pid"; fail "folded close printed a wake reason: $(cat "$out")"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "folded close enqueued a durable wake"; }
  printf 'blocked: worker still needs help\n' >> "$status_file"
  wait_for_exit "$pid" 600 || fail "a later worker line after a folded close was swallowed"
  grep -F "signal: $status_file" "$out" >/dev/null \
    || fail "the later worker line did not surface as a signal"
  pass "a close after OPEN DECISIONS fold never wakes its own home, and the next real note still does"
}

# Any actor's drain folds OPEN DECISIONS, including a Pi branch drain, so a
# fold is no proof the watcher's owner saw the line. A fresh worker decision the
# fold already read must still wake when this home appended nothing.
test_folded_worker_decision_without_home_append_still_wakes() {
  local dir state fakebin out status_file pid
  dir=$(make_case folded-decision-wakes); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'working: building\n' > "$status_file"
  prime_status_seen "$state" "$status_file" || fail "could not prime the announced baseline"
  printf 'needs-decision [key=k3]: pick a region\n' >> "$status_file"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2>"$dir/fold.err" \
    || fail "the OPEN DECISIONS fold drain failed"
  export FM_FAKE_CREW_STATE='state: unknown · source: none · idle worker'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_due_delivery "$state" "$pid" 600 || fail "a folded worker decision with no home append was swallowed"
  grep -F "signal: $status_file" "$out" >/dev/null \
    || fail "the folded worker decision did not surface as a signal: $(cat "$out")"
  pass "a folded worker decision with no home append still wakes"
}

# Two distinct --resolve-key answers do not classify the worker's earlier
# decisions. The watcher still reads the whole span, whose closed decisions
# stay quiet under fc6fe65f's event-only signal policy. Its own classification
# then covers the answers, and a later real blocker still wakes. The ledger's
# separate ownership guarantee is pinned at library level by
# test_separate_self_announced_answers_after_fold_are_owned.
test_separate_self_announced_answers_after_fold_stay_quiet() {
  local dir state fakebin out status_file pid rc answer
  dir=$(make_case multi-answer-fold); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  status_file="$state/task.status"
  {
    printf 'needs-decision [key=k1]: pick REST or RPC\n'
    printf 'needs-decision [key=k2]: pick us-east or eu-west\n'
  } > "$status_file"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2>"$dir/fold.err" \
    || fail "the OPEN DECISIONS fold drain failed"
  for answer in 'resolved [key=k1]: answered: REST' 'resolved [key=k2]: answered: eu-west'; do
    rc=0
    FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"; fm_wake_status_append_self_announced "$2" "$3" "$4"
    ' _ "$ROOT/bin/fm-wake-lib.sh" "$state" "$status_file" "$answer" || rc=$?
    [ "$rc" -eq 1 ] || fail "an answer over unclassified worker decisions did not fail toward waking (rc=$rc)"
  done
  export FM_FAKE_CREW_STATE='state: unknown · source: none · idle worker'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "already-answered worker decisions re-woke the watcher: $(cat "$out")"
  fi
  [ ! -s "$out" ] || { reap "$pid"; fail "closed decisions printed a wake reason: $(cat "$out")"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "closed decisions enqueued a durable wake"; }
  # Observe another cycle of the same quiet watcher. Stopping it would create
  # a genuine downtime episode independently of the already-answered decisions.
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "the owned answers re-woke the watcher: $(cat "$out")"
  fi
  [ ! -s "$out" ] || { reap "$pid"; fail "the owned answers printed a wake reason: $(cat "$out")"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "the owned answers enqueued another durable wake"; }
  printf 'blocked: need staging credentials\n' >> "$status_file"
  wait_for_exit "$pid" 600 || fail "a later worker line after two owned answers was swallowed"
  grep -F "signal: $status_file" "$out" >/dev/null \
    || fail "the later worker line did not surface as a signal"
  pass "separate answers close the unclassified decisions quietly, and the next real note still wakes"
}

test_self_announced_close_after_fold_still_surfaces_folded_worker_failure() {
  local dir state fakebin out status_file pid rc
  dir=$(make_case self-close-folded-failure); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'needs-decision [key=budget]: approve spend?\n' > "$status_file"
  prime_status_seen "$state" "$status_file" || fail "could not prime the announced baseline"
  # While no watcher runs, the worker reports a failure and moves on. The
  # session-start fold reads through both lines but lists only the open
  # decision, so the supervisor's close must not hide the failure.
  printf 'failed: crew c3 hit an unrecoverable migration error\nworking: retrying c3 in a fresh worktree\n' \
    >> "$status_file"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    status_open_decisions_incremental "$2" >/dev/null
  ' _ "$ROOT/bin/fm-classify-lib.sh" "$status_file" \
    || fail "could not fold the open decision"
  rc=0
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_wake_status_append_self_announced "$2" "$3" "resolved [key=budget]: answered: approved"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state" "$status_file" || rc=$?
  [ "$rc" -eq 1 ] || fail "a close over a folded worker failure was self-announced (rc=$rc)"
  export FM_FAKE_CREW_STATE='state: unknown · source: none · idle worker'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 600 || fail "the folded worker failure was swallowed by the supervisor's close"
  grep -F "signal: $status_file" "$out" >/dev/null \
    || fail "the folded worker failure did not surface as a signal: $(cat "$out")"
  pass "a close after OPEN DECISIONS fold still surfaces a worker failure inside the folded span"
}

test_self_announced_close_after_fold_still_surfaces_folded_secondmate_lines() {
  local dir state fakebin out status_file pid rc lagging n=0
  # A secondmate's note carries no captain verb, and a decision the mate
  # raised and closed itself is never listed as open; the fold shows neither,
  # yet both are parent-directed content and must still wake.
  for lagging in 'note: vendor quote arrived, holding it for the parent' \
    $'needs-decision [key=vendor]: vendor A or B?\nresolved [key=vendor]: picked vendor B myself, cheaper'; do
    n=$((n + 1))
    dir=$(make_case "self-close-folded-mate-$n"); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
    status_file="$state/mate.status"
    printf 'kind=secondmate\n' > "$state/mate.meta"
    printf 'needs-decision [key=budget]: approve spend?\n' > "$status_file"
    prime_status_seen "$state" "$status_file" || fail "could not prime the announced baseline"
    printf '%s\n' "$lagging" >> "$status_file"
    FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      status_open_decisions_incremental "$2" >/dev/null
    ' _ "$ROOT/bin/fm-classify-lib.sh" "$status_file" \
      || fail "could not fold the open decision"
    rc=0
    FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      fm_wake_status_append_self_announced "$2" "$3" "resolved [key=budget]: answered: approved"
    ' _ "$ROOT/bin/fm-wake-lib.sh" "$state" "$status_file" || rc=$?
    [ "$rc" -eq 1 ] || fail "a close over folded secondmate lines was self-announced (rc=$rc): $lagging"
    export FM_FAKE_CREW_STATE='state: working · source: pane · harness busy'
    watch_bg "$state" "$fakebin" "$out"
    pid=$!
    wait_for_due_delivery "$state" "$pid" 600 || fail "the supervisor's close swallowed folded secondmate lines: $lagging"
    grep -F "signal: $status_file" "$out" >/dev/null \
      || fail "folded secondmate lines did not surface as a signal: $(cat "$out")"
  done
  pass "a close after OPEN DECISIONS fold still surfaces unlisted secondmate lines inside the folded span"
}

# --- actionable wakes are surfaced (queue + exit) ---------------------------

test_actionable_signal_surfaced() {
  local dir state fakebin out drain_out status_file pid
  dir=$(make_case actionable-signal); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  status_file="$state/task.status"
  printf 'working: setup\nneeds-decision: pick A or B\n' > "$status_file"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_due_delivery "$state" "$pid" 600 || fail "watcher did not exit for an actionable needs-decision signal"
  grep -F "signal: $status_file" "$out" >/dev/null || fail "watcher did not print the actionable signal reason"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the actionable signal failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$status_file" >/dev/null || fail "actionable signal was not queued"
  [ -s "$state/.hb-surfaced-task" ] || fail "actionable signal did not record the surfaced marker"
  pass "captain-relevant signal is surfaced (queue + exit) and marked surfaced"
}

# Workers report questions through status instead of opening a native selector.
test_codex_question_reported_as_blocked() {
  local dir state fakebin out question
  dir=$(make_case codex-question); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  # Exact selector text extracted from installed codex-cli 0.166.0.
  question='Submit with unanswered questions? Proceed / Return to the first unanswered question / Go back'
  printf 'blocked: %s\n' "$question" > "$state/task.status"
  watch_bg "$state" "$fakebin" "$out"
  wait_for_exit "$!" 100 || fail "watcher did not surface the reported Codex question"
  grep -F "signal: $state/task.status" "$out" >/dev/null \
    || fail "reported Codex question did not wake firstmate"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/drain.out" 2>/dev/null \
    || fail "drain after the reported Codex question failed"
  assert_grep "$state/task.status" "$dir/drain.out" "reported question status was not queued"
  [ "$(status_span_first_actionable "$state/task.status" 0)" = "blocked: $question" ] \
    || fail "reported question or options were lost"
  pass "reported Codex selector question wakes firstmate with its question and options intact"
}

# A needs-decision status append surfaced through this actionable signal path
# must skip the Pi supervision branch and reach main directly
# (docs/supervision-branch.md "Autonomy"). The row still
# queues as an ordinary signal-kind wake - fm-branch-dispatch.ts's
# scopeForUnreadWake tells it apart from a routine signal by this payload
# marker, not by kind.
test_needs_decision_signal_payload_marked_for_branch_exclusion() {
  local dir state fakebin out status_file pid
  dir=$(make_case needs-decision-payload); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'working: setup\nneeds-decision: pick A or B\n' > "$status_file"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_due_delivery "$state" "$pid" 600 || fail "watcher did not exit for an actionable needs-decision signal"
  grep -F "$(printf 'signal\ttask.status\tneeds-decision:')" "$state/.wake-queue" >/dev/null \
    || fail "a needs-decision signal row was not payload-marked for branch exclusion: $(cat "$state/.wake-queue")"
  pass "a needs-decision signal row's queued payload is marked needs-decision: for branch exclusion"
}

# A needs-decision whose key transition was rejected by the reserved-key
# vocabulary is reported as a "reconciliation-required: " wrapped event
# (fm-classify-lib.sh's status_span_first_actionable_record), but it is still a
# needs-decision signal that this path routes directly to main - the payload
# marker must not be fooled by that wrapper.
test_needs_decision_reconciliation_required_still_marked() {
  local dir state fakebin out status_file pid
  dir=$(make_case needs-decision-reconciliation); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'needs-decision [key=pending-reply-x]: unrelated request\nworking: awaiting reconciliation\n' \
    > "$status_file"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_due_delivery "$state" "$pid" 600 || fail "watcher did not exit for a rejected-reserved-key needs-decision"
  grep -F "$(printf 'signal\ttask.status\tneeds-decision:')" "$state/.wake-queue" >/dev/null \
    || fail "a reconciliation-required needs-decision row was not payload-marked for branch exclusion: $(cat "$state/.wake-queue")"
  pass "a reconciliation-required needs-decision row's queued payload is still marked needs-decision:"
}

# A transferred decision retains its main-only routing when the worker is busy.
# The decision row and its transfer must both exist for a real transfer.
test_captain_held_signal_payload_marked_for_branch_exclusion() {
  local dir state fakebin out status_file pid
  dir=$(make_case captain-held-signal-payload); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'needs-decision [key=route]: choose a route\ncaptain-held [key=route]: awaiting the captain\n' > "$status_file"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · still wrapping up'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_due_delivery "$state" "$pid" 600 || { reap "$pid"; fail "transferred decision was not delivered: $(cat "$out")"; }
  grep -F "signal: $status_file" "$out" >/dev/null \
    || fail "a transferred decision changed its wake reason: $(cat "$out")"
  grep -F "$(printf 'signal\ttask.status\tneeds-decision:')" "$state/.wake-queue" >/dev/null \
    || fail "a transferred decision lost main-only routing: $(cat "$state/.wake-queue")"
  pass "a transferred decision retains main-only routing while the crew is still working"
}

test_pending_reply_escalation_signal_payload_marked_for_branch_exclusion() {
  local dir state fakebin out status_file pid corr
  dir=$(make_case pending-reply-escalation-payload); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  status_file="$state/task.status"
  corr=0123456789abcdef
  printf 'blocked [key=pending-reply-%s]: pending-reply-missed: task=task pending-reply-id=%s request=finish report\n' \
    "$corr" "$corr" > "$status_file"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 600 || fail "watcher did not exit for a pending-reply escalation"
  grep -F "$(printf 'signal\ttask.status\tneeds-decision:')" "$state/.wake-queue" >/dev/null \
    || fail "a pending-reply escalation was not payload-marked for branch exclusion: $(cat "$state/.wake-queue")"
  pass "a pending-reply second-mate escalation is marked for main-only routing"
}

test_ordinary_blocked_signal_payload_remains_branch_eligible() {
  local dir state fakebin out status_file pid
  dir=$(make_case ordinary-blocked-payload); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'blocked [key=dependency]: waiting for an upstream release\n' > "$status_file"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 600 || fail "watcher did not exit for an ordinary blocked event"
  grep -F "$(printf 'signal\ttask.status\tsignal:')" "$state/.wake-queue" >/dev/null \
    || fail "an ordinary blocked event lost branch-eligible routing: $(cat "$state/.wake-queue")"
  if grep -F "$(printf 'signal\ttask.status\tneeds-decision:')" "$state/.wake-queue" >/dev/null; then
    fail "an ordinary blocked event was marked as a second-mate escalation"
  fi
  pass "an ordinary blocked event remains branch-eligible"
}

# A routine (non-needs-decision) captain-relevant event must keep its ordinary
# payload: only a genuine needs-decision gets the exclusion marker.
test_routine_signal_payload_not_marked_needs_decision() {
  local dir state fakebin out status_file pid
  dir=$(make_case routine-signal-payload); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'working: setup\ndone: migration complete ; needs-decision: documented in follow-up\n' > "$status_file"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_due_delivery "$state" "$pid" 600 || fail "watcher did not exit for an actionable done signal"
  grep -F "$(printf 'signal\ttask.status\tneeds-decision:')" "$state/.wake-queue" >/dev/null \
    && fail "a routine done signal was incorrectly payload-marked needs-decision: $(cat "$state/.wake-queue")"
  grep -F "$(printf 'signal\ttask.status\tsignal:')" "$state/.wake-queue" >/dev/null \
    || fail "a routine signal lost its ordinary payload: $(cat "$state/.wake-queue")"
  pass "a routine event containing a needs-decision phrase keeps its ordinary payload, unmarked"
}

# The reported bug, end to end through a real watcher: a crew reports something
# the captain must act on and then keeps appending routine progress, which is
# ordinary while the watcher lingers its signal grace window to coalesce a status
# write with the same turn's turn-end. Classifying only the last line reads the
# batch as routine, and because the crew IS provably working the no-verb fallback
# absorbs it too - the .seen-* suppressor then advances and nothing ever re-reads
# the event, so the work stalls with the captain never told.
test_actionable_signal_survives_a_later_routine_append() {
  local dir state fakebin out drain_out status_file sig pid
  dir=$(make_case actionable-masked); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  status_file="$state/task.status"
  # Everything through "working: setup" was already classified, so this asserts
  # the newly appended span, not merely a whole-file re-read.
  printf 'working: setup\n' > "$status_file"
  sig=$(seen_sig "$status_file"); printf '%s' "$sig" > "$state/.seen-task_status"
  printf 'needs-decision: pick A or B\nworking: still tidying the branch\n' >> "$status_file"
  # Positive evidence the crew is still working, so the no-verb fallback cannot
  # rescue the wake: only reading the event itself can surface it.
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_due_delivery "$state" "$pid" 600 \
    || { reap "$pid"; fail "watcher absorbed a needs-decision hidden behind a later working: line"; }
  grep -F "signal: $status_file" "$out" >/dev/null || fail "watcher did not print the actionable signal reason"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the masked signal failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$status_file" >/dev/null \
    || fail "the masked actionable signal was not queued"
  unset FM_FAKE_CREW_STATE
  pass "a captain event hidden behind a later routine append is still surfaced (queue + exit)"
}

test_new_pause_signal_wakes() {
  local dir state out status_file pid
  dir=$(make_case pause-signal); state="$dir/state"; out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'working: setup\npaused [at=1]: awaiting an external event\nworking: tidying\n' > "$status_file"
  watch_bg "$state" "$dir/fakebin" "$out"
  pid=$!
  wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "a routine pause woke the watcher: $(cat "$out")"; }
  reap "$pid"
  [ ! -s "$out" ] || fail "a pause printed an individual wake"
  [ -s "$state/.watch-info" ] || fail "the informational status was not recorded for its batch"
  pass "a new pause and later progress stay informational"
}

# Replay the real delivered coverage row: recovery must obey its existing
# delivery owner instead of treating every unacknowledged row as a new event.
test_delivered_process_event_does_not_rewake_recovery() {
  local dir state pid key marker
  dir=$(make_case delivered-procevent); state="$dir/state"
  key=procevent:board:unattended:episode:123
  append_wake "$state" check "$key" 'check: coverage unavailable' || fail 'fixture publication failed'
  marker=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; procevent_surfaced_marker "$2"' _ "$WATCH" "$key")
  touch "$marker"
  watch_bg "$state" "$dir/fakebin" "$dir/watch.out" env FM_WATCH_HANDLING_SUCCESSOR=1
  pid=$!
  wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail 'a delivered process event rewoke recovery'; }
  [ ! -s "$dir/watch.out" ] || { reap "$pid"; fail 'recovery printed a duplicate'; }
  append_wake "$state" check procevent:board:2 'check: new Lavish message' || { reap "$pid"; fail 'new message append failed'; }
  wait_for_exit "$pid" 600 || { reap "$pid"; fail 'an actually new message was hidden'; }
  grep -F 'procevent:board:2' "$dir/watch.out" >/dev/null || fail 'new result did not deliver'
  [ -e "$marker" ] || fail 'the delivery owner marker was discarded'
  pass 'recovery ignores delivered process events and immediately delivers a new message'
}

test_review_delivery_before_pause() (
  local dir state status project worktree sha older action_dir key action note rc seq
  dir=$(make_case review-delivery-before-pause)
  state="$dir/state"
  status="$state/delivery.status"
  project="$dir/project"
  worktree="$dir/copy"
  action_dir="$state/primary-actions/delivery"
  export FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config"
  export PATH="$dir/fakebin:$PATH" FM_DIAGNOSTICS=0

  mkdir "$worktree" || fail 'could not create fixture directory'
  git -C "$worktree" init -q || fail 'could not create delivery repo'
  git_commit() {
    git -C "$worktree" -c user.name=Fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false \
      commit -q --allow-empty -m "$1"
  }
  git_commit base || fail 'could not commit base'
  older=$(git -C "$worktree" rev-parse HEAD) || fail 'could not resolve base'
  git -C "$worktree" branch fm/delivery "$older" || fail 'could not record the usual task branch'
  git -C "$worktree" checkout -qb fm/prepared-review || fail 'could not select separate review branch'
  git_commit review || fail 'could not commit review'
  sha=$(git -C "$worktree" rev-parse HEAD) || fail 'could not resolve review head'
  git clone -q --bare "$worktree" "$project" || fail 'could not create shared project refs'
  printf 'kind=ship\nmode=local-only\nworktree=%s\nproject=%s\nbranch=fm/delivery\n' "$worktree" "$project" > "$state/delivery.meta"
  printf 'kind=ship\n' > "$state/dependency.meta"
  key="review-$sha"
  action="Review $sha (owner=primary-pc, reviewer=reviewer-pc)"
  note='Wait for review and the test dependency [wait-task=dependency]'

  status_cli() { bash "$ROOT/bin/fm-task-status.sh" delivery "$@"; }
  declare_review() {
    status_cli paused "$note" --key review-wait --review-required "$1" "$2" reviewer-pc
  }

  status_cli working "Routine update with $sha" || fail 'routine update failed'
  status_cli paused "Evidence only [review-action=$key] $sha" --key observation || fail 'routine pause failed'
  [ ! -s "$state/.wake-queue" ] && [ ! -d "$action_dir" ] || fail 'free text produced a review'
  cp "$status" "$dir/history" || fail 'could not save historical statuses'

  mkdir "$dir/unavailable-queue" || fail 'could not block the queue append'
  rc=0
  FM_WAKE_QUEUE="$dir/unavailable-queue" declare_review "$sha" primary-pc > "$dir/error" 2>&1 || rc=$?
  [ -f "$action_dir/$key" ] || fail "failed publication did not stage the review: $(cat "$dir/error")"
  expect_code 1 "$rc" 'blocked check append'
  assert_grep 'retry the same delivery' "$dir/error" 'missing retry instruction'
  [ "$(cat "$action_dir/$key")" = "$action" ] || fail 'the staged action lost the SHA or assignees'
  [ ! -s "$state/.wake-queue" ] || fail 'failed check changed the queue'
  cmp -s "$dir/history" "$status" || fail 'failed check confirmed the pause'

  rc=0
  declare_review "$older" primary-pc > "$dir/error" 2>&1 || rc=$?
  expect_code 2 "$rc" 'commit outside the head of the assigned copy'
  git -C "$project" update-ref refs/heads/fm/prepared-review "$older" "$sha" || fail 'could not move shared branch'
  rc=0
  declare_review "$sha" primary-pc > "$dir/error" 2>&1 || rc=$?
  expect_code 2 "$rc" 'commit outside the head of the shared branch'
  assert_grep 'assigned copy and shared branch' "$dir/error" 'missing explanation for mismatched SHA'
  assert_absent "$action_dir/review-$older" 'unverified SHA created a review'
  [ ! -s "$state/.wake-queue" ] || fail 'unverified SHA published a review'
  cmp -s "$dir/history" "$status" || fail 'unverified SHA recorded a pause'
  git -C "$project" update-ref refs/heads/fm/prepared-review "$sha" "$older" || fail 'could not restore shared branch'

  rc=0
  declare_review "$sha" other-owner > "$dir/error" 2>&1 || rc=$?
  expect_code 1 "$rc" 'conflicting retry'
  assert_grep 'different description' "$dir/error" 'retry changed the assigned owner'

  git -C "$worktree" checkout -q fm/delivery || fail 'could not return to the usual task branch'

  # Fail the proof rename after the queue append, then acknowledge through a separate native consumer.
  FM_REAL_MV=$(command -v mv)
  export FM_REAL_MV
  cat > "$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
if [ "${FM_TEST_CHECK_RENAME_FAIL:-0}" = 1 ]; then
  for arg; do
    case "$arg" in */.check-published-*) exit 77 ;; esac
  done
fi
exec "$FM_REAL_MV" "$@"
SH
  chmod +x "$dir/fakebin/mv"
  rc=0
  FM_TEST_CHECK_RENAME_FAIL=1 declare_review "$sha" primary-pc > "$dir/error" 2>&1 || rc=$?
  expect_code 1 "$rc" 'interrupted check publication from the usual branch'
  cmp -s "$dir/history" "$status" || fail 'interrupted publication confirmed the pause'
  rc=0
  status_cli paused 'A different declaration for the same SHA' --review-required "$sha" primary-pc reviewer-pc \
    > "$dir/error" 2>&1 || rc=$?
  expect_code 1 "$rc" 'retry with different delivery'
  assert_grep 'different description or delivery' "$dir/error" 'retry changed the verified declaration'
  [ "$(awk -F '\t' '$3 == "check" {print $4}' "$state/.wake-queue")" = "primary-action:delivery:$key" ] ||
    fail 'interrupted publication did not leave exactly one native check'

  bash "$DRAIN" > "$dir/drain.out" 2> "$dir/drain.err" || fail 'the native consumer could not read the check'
  assert_grep "$action" "$dir/drain.out" 'the consumer lost the SHA or assignees'
  ack_drain_output "$state" "$dir/drain.out" "$dir/drain.err" || fail 'the native consumer could not acknowledge the check'
  seq=$(cat "$state/.wake-queue.seq")
  bash "$ROOT/bin/fm-primary-action.sh" resolve delivery "$key" || fail 'could not close the review'

  declare_review "$sha" primary-pc || fail 'native retry did not confirm the pause'
  mkdir -p "$dir/data/delivery" || fail 'could not add a scope after the historical delivery'
  printf '{}\n' > "$dir/data/delivery/review-focus.json"
  declare_review "$sha" primary-pc || fail 'replaying the confirmed declaration failed'
  assert_grep "[review-action=$key] [review-owner=primary-pc] [reviewer=reviewer-pc]" "$status" 'pause lost review link'
  [ "$(status_wait_task_id "$(status_declared_wait_line "$status")")" = dependency ] || fail 'pause lost its wait dependency'
  assert_absent "$action_dir/$key" 'retry reopened the closed review'
  [ "$(cat "$action_dir/.check-published-$key")" = "$action" ] || fail 'publication receipt lost the SHA or assignees'
  [ "$(cat "$state/.wake-queue.seq")" = "$seq" ] && [ ! -s "$state/.wake-queue" ] || fail 'retry duplicated the check'
  [ "$(wc -l < "$status" | tr -d ' ')" = 3 ] || fail 'retry duplicated the pause'
  sed -n '1,2p' "$status" > "$dir/history-after"
  cmp -s "$dir/history" "$dir/history-after" || fail 'delivery rewrote historical statuses'
  pass 'review delivery verifies the local SHA and confirms one check before pausing'
)

test_review_delivery_requires_focal_evidence() (
  local dir state repo data review sha older copy artifact key rc task
  dir=$(make_case review-evidence)
  state="$dir/state"; repo="$dir/repo"; data="$dir/data"
  export FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$dir/config"
  export PATH="$dir/fakebin:$PATH" FM_DIAGNOSTICS=0
  mkdir -p "$repo" "$data/delivery" "$data/foreign" || fail 'cannot create review fixture'
  git -C "$repo" init -q || fail 'cannot create candidate repo'
  cat > "$repo/focus.sh" <<'SH'
case "$1" in
  deadline) printf 'ok deadline preserved\n' ;;
  late) printf 'not ok close after deadline\n'; exit 1 ;;
  hanging) printf 'not ok close after deadline\n'; sleep 30 ;;
  effects) printf 'ok exact closure list\n' ;;
  extra) printf 'not ok unexpected close\n'; exit 1 ;;
  lax) printf 'ok exact closure list\n' ;;
  other-failure) printf 'not ok fixture could not start\n'; exit 1 ;;
esac
SH
  git -C "$repo" add focus.sh || fail 'cannot stage fixture'
  for task in base candidate; do
    git -C "$repo" -c user.name=Fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false \
      commit -q --allow-empty -m "$task" || fail 'cannot commit fixture'
  done
  sha=$(git -C "$repo" rev-parse HEAD) || fail 'cannot read candidate SHA'
  older=$(git -C "$repo" rev-parse HEAD^) || fail 'cannot read previous SHA'
  key="review-$sha"
  git -C "$repo" branch -M fm/delivery || fail 'cannot name candidate branch'
  git clone -q --bare "$repo" "$dir/project" || fail 'cannot make the shared copy'
  for task in delivery foreign; do
    printf 'kind=ship\nmode=local-only\nyolo=on\nworktree=%s\nproject=%s\n' "$repo" "$dir/project" > "$state/$task.meta"
  done
  export FM_TASK_ID=delivery
  cat > "$data/delivery/review-focus.json" <<'JSON'
{
  "deadline": {
    "timeout_seconds": 2,
    "candidate": {"argv": ["bash", "focus.sh", "deadline"], "line": "ok deadline preserved"},
    "control": {"argv": ["bash", "focus.sh", "late"], "exit": 1, "line": "not ok close after deadline"}
  },
  "closures": {
    "timeout_seconds": 2,
    "candidate": {"argv": ["bash", "focus.sh", "effects"], "line": "ok exact closure list"},
    "control": {"argv": ["bash", "focus.sh", "extra"], "exit": 1, "line": "not ok unexpected close"}
  }
}
JSON
  copy="$data/delivery/review-focus.json"
  cp "$copy" "$data/foreign/review-focus.json" || fail 'cannot copy fixture scope'
  artifact="$data/delivery/review-evidence/$sha"
  review="$state/primary-actions/delivery"

  status_cli() { bash "$ROOT/bin/fm-task-status.sh" "$FM_TASK_ID" "$@"; }
  deliver() { status_cli paused 'Wait for exact-SHA review' --review-required "$sha" primary reviewer; }
  capture() {
    local head=$1 focus=$2 role=$3 case_name=$4
    status_cli review-evidence "$head" "$focus" "$role" -- bash focus.sh "$case_name"
  }
  refuse() {
    local expected=$1
    rc=0
    deliver > "$dir/result" 2>&1 || rc=$?
    expect_code 2 "$rc" "$expected"
    assert_grep "$expected" "$dir/result" 'review rejection lacks the failed focus or reason'
    assert_absent "$review/$key" 'rejected delivery staged a review'
    assert_absent "$state/review-deliveries/delivery/$sha" 'rejected delivery staged an intent'
    [ ! -s "$state/.wake-queue" ] || fail 'rejected delivery published a wake'
    [ ! -e "$state/delivery.status" ] || fail 'rejected delivery paused the worker'
  }

  refuse 'deadline candidate: missing evidence'
  git -C "$repo" checkout -q --detach "$older" || fail 'cannot switch to the previous candidate'
  capture "$older" deadline candidate deadline || fail 'cannot capture older evidence'
  git -C "$repo" checkout -q fm/delivery || fail 'cannot restore the candidate'
  mkdir -p "$artifact" || fail 'cannot prepare evidence fixture'
  cp "$data/delivery/review-evidence/$older/deadline.candidate.json" "$artifact/" || fail 'cannot stage stale evidence'
  refuse 'deadline candidate: evidence belongs to another SHA'
  FM_TASK_ID=foreign capture "$sha" deadline candidate deadline || fail 'cannot capture evidence for another task'
  cp "$data/foreign/review-evidence/$sha/deadline.candidate.json" "$artifact/" || fail 'cannot stage foreign evidence'
  refuse 'deadline candidate: evidence belongs to another task or project'
  touch "$repo/uncommitted" || fail 'cannot dirty candidate'
  capture "$sha" deadline candidate deadline > "$dir/result" 2>&1 && fail 'an uncommitted input supplied evidence'
  assert_grep 'clean candidate copy' "$dir/result" 'capture did not explain the dirty tree'
  rm -f -- "$repo/uncommitted"
  capture "$sha" deadline candidate deadline || fail 'cannot capture deadline candidate'
  refuse 'deadline control: missing evidence'
  printf '{}\n' > "$artifact/deadline.control.json"
  refuse 'deadline control: incomplete evidence'
  cp "$copy" "$dir/approved-scope"
  sed 's/"late"/"hanging"/' "$dir/approved-scope" > "$copy"
  capture "$sha" deadline control hanging > "$dir/result" 2>&1 && fail 'a hung executor supplied a negative verdict'
  assert_grep 'executor deadline expired' "$dir/result" 'hang did not hit the separate executor deadline'
  cp "$dir/approved-scope" "$copy"
  capture "$sha" deadline control late || fail 'the deadline control did not distinguish late closure'
  capture "$sha" closures candidate effects || fail 'cannot capture closure candidate'
  for task in lax other-failure; do
    sed "s/\"extra\"/\"$task\"/" "$dir/approved-scope" > "$copy"
    capture "$sha" closures control "$task" > "$dir/result" 2>&1 && fail 'a permissive or unrelated failure was accepted'
    assert_grep 'expected executor verdict' "$dir/result" 'control rejection did not name the verdict'
    refuse 'deadline candidate: evidence belongs to a different focus contract'
  done
  cp "$dir/approved-scope" "$copy"
  refuse 'closures control: missing evidence'
  capture "$sha" closures control extra || fail 'the closure control did not distinguish an extra close'
  mv "$copy" "$dir/removed-scope" || fail 'cannot stage the missing scope'
  refuse 'review-focus.json is missing'
  mv "$dir/removed-scope" "$copy" || fail 'cannot restore scope'

  deliver || fail 'verified candidate was rejected'
  deliver || fail 'replay of verified delivery failed'
  [ "$(awk -F '\t' '$3 == "check" {print $4}' "$state/.wake-queue")" = "primary-action:delivery:$key" ] || fail 'delivery did not publish exactly one native check'
  [ "$(cat "$review/.check-published-$key")" = "Review $sha (owner=primary, reviewer=reviewer)" ] || fail 'missing exact-SHA review receipt'
  [ "$(wc -l < "$state/delivery.status" | tr -d ' ')" = 1 ] || fail 'delivery did not record exactly one pause'
  pass 'formal review requires current deadline and closure verdicts for the same task, scope and SHA'
)

test_queued_result_precedes_routine_status_scan() {
  local dir state pid n
  dir=$(make_case queued-result-priority); state="$dir/state"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-task-status.sh" result 'done' 'ready for review' || fail 'result publication failed'
  n=0
  while [ "$n" -lt 30 ]; do
    printf 'working: routine progress\n' > "$state/routine-$n.status"
    n=$((n + 1))
  done
  # A raw wait would publish a second row if the unrelated status scan ran
  # first. The queue makes that ordering observable independently of host load.
  printf 'blocked: waiting for access\n' > "$state/raw-wait.status"
  watch_bg "$state" "$dir/fakebin" "$dir/out" env FM_HOME="$dir" FM_WATCH_HANDLING_SUCCESSOR=0
  pid=$!
  wait_for_exit "$pid" 1200 || fail "watcher did not finish delivering the queued result: $(cat "$dir/out")"
  grep -E '^(signal:|check:)' "$dir/out" >/dev/null || fail 'result produced no wake'
  grep "$(printf '\tsignal\tresult.status\t')" "$state/.wake-queue" >/dev/null || fail 'result disappeared from queue'
  if grep -Fq "$(printf '\tsignal\traw-wait.status\t')" "$state/.wake-queue"; then
    fail 'the unrelated status scan published a wait before delivering the queued result'
  fi
  pass 'queued result wakes before unrelated routine statuses are scanned'
}

test_cli_delivery_does_not_reappear_as_heartbeat() {
  local dir state pid worker started
  dir=$(make_case cli-delivery); state="$dir/state"
  date +%s > "$state/.last-info-summary"
  started=$(date +%s)
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-task-status.sh" question needs-decision '[key=color] choose blue or green' || fail 'CLI publication failed'
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-task-status.sh" result 'done' 'result ready' || fail 'completion publication failed'
  for worker in relay history; do
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-task-status.sh" "$worker" needs-decision "[key=$worker] ordinary question" || fail 'question publication failed'
  done
  watch_bg "$state" "$dir/fakebin" "$dir/first.out" env FM_HOME="$dir" FM_HEARTBEAT=1
  pid=$!
  wait_for_exit "$pid" 1200 || { reap "$pid"; fail 'CLI actions were not delivered promptly'; }
  [ "$(( $(date +%s) - started ))" -lt 60 ] || fail 'CLI actions took at least one minute'
  [ -s "$dir/first.out" ] && [ "$(wc -l < "$state/.wake-queue")" -ge 4 ] || fail 'actions were lost before acknowledgement'
  [ "$(status_presentation_marker_offset "$state/.hb-surfaced-question" "$state/question.status")" = "$(size_of "$state/question.status")" ] || fail 'delivery did not mark its status snapshot'
  ack_stopped_cycle "$state" || fail 'could not acknowledge CLI question'
  watch_bg "$state" "$dir/fakebin" "$dir/second.out" env FM_HOME="$dir" FM_HEARTBEAT=1 FM_WATCH_HANDLING_SUCCESSOR=1
  pid=$!
  wait_poll_cycle "$state" "$pid" 1200 || { reap "$pid"; fail 'delivered CLI question reappeared'; }
  wait_poll_cycle "$state" "$pid" 1200 || { reap "$pid"; fail 'next heartbeat duplicated the question'; }
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash "$ROOT/bin/fm-task-status.sh" question needs-decision '[key=window] choose a window' || { reap "$pid"; fail 'new question publication failed'; }
  wait_for_exit "$pid" 1200 || { reap "$pid"; fail 'new CLI question was not delivered promptly'; }
  [ -s "$dir/second.out" ] || fail 'new question had no delivery'
  ack_stopped_cycle "$state" || fail 'second batch acknowledgement failed'
  watch_bg "$state" "$dir/fakebin" "$dir/failure.out" env FM_HOME="$dir"
  pid=$!
  printf 'failed: raw status publication failed\n' >> "$state/question.status"
  wait_for_exit "$pid" 1200 || { reap "$pid"; fail 'raw failure was delayed by the ordinary interval'; }
  [ -s "$dir/failure.out" ] || fail 'raw failure did not deliver'
  pass 'CLI actions deliver promptly, survive until acknowledgement, and new questions wake again'
}

test_raw_wait_keeps_urgency_until_delivery() {
  local dir state verb offset
  for verb in blocked needs-decision; do
    dir=$(make_case "raw-wait-$verb"); state="$dir/state"
    printf '%s [key=access]: missing service\n' "$verb" > "$state/worker.status"
    date +%s > "$state/.last-info-summary"
    (
      export FM_HOME="$dir" FM_STATE_OVERRIDE="$state"
      # shellcheck source=/dev/null # Production modules are linted separately.
      . "$WATCH"
      # shellcheck disable=SC2329 # Called indirectly by worker_wait_signal_tick.
      home_summary_refresh_detached() { :; }
      worker_wait_signal_tick
    ) > "$dir/output" || fail "raw wait processing failed"
    offset=$(status_presentation_marker_offset "$state/.hb-surfaced-worker" "$state/worker.status")
    [ -s "$dir/output" ] && [ "$offset" = "$(size_of "$state/worker.status")" ] || fail "raw $verb lost urgency before delivery"
    [ "$(wc -l < "$state/.wake-queue")" = 1 ] || fail "raw wait lost its durable row"
  done
  pass "raw blockers and questions deliver immediately and remain queued"
}

test_queued_delivery_marks_only_successful_snapshot() {
  local dir state endpoint mode
  for mode in append failure; do
    dir=$(make_case "delivery-snapshot-$mode"); state="$dir/state"
    printf 'needs-decision [key=first]: first question\n' > "$state/question.status"
    endpoint=$(size_of "$state/question.status")
    printf '%s\n' "$(( $(date +%s) - 3600 ))" > "$state/.last-info-summary"
    (
      export FM_HOME="$dir" FM_STATE_OVERRIDE="$state"
      # shellcheck source=/dev/null # Production modules are linted separately.
      . "$WATCH"
      fm_wake_append signal question.status "needs-decision: $state/question.status"
      if [ "$mode" = append ]; then
        # shellcheck disable=SC2329 # wake calls the overridden output primitive.
        echo() {
          if [ "${1:-}" = 'check: snapshot-test' ]; then
            printf 'needs-decision [key=second]: concurrent question\n' >> "$state/question.status"
          fi
          builtin echo "$@"
        }
        wake 'check: snapshot-test'
      else
        # shellcheck disable=SC2329 # wake calls the overridden output primitive.
        echo() { return 1; }
        wake 'check: snapshot-test'
      fi
    ) > "$dir/output"
    if [ "$mode" = failure ]; then
      [ ! -e "$state/.hb-surfaced-question" ] || fail 'failed output marked status delivered'
      [ -s "$state/.wake-queue" ] || fail 'failed output lost queue'
    else
      [ "$(status_presentation_marker_offset "$state/.hb-surfaced-question" "$state/question.status")" = "$endpoint" ] || fail 'concurrent append was marked delivered'
      FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash -c '. "$1"; heartbeat_scan_finds_actionable' _ "$WATCH" || fail 'heartbeat missed the concurrent question'
    fi
  done
  pass 'queued delivery preserves concurrent appends and failed-output recovery'
}

test_endpoint_snapshots_commit_only_after_delivery() {
  local dir state endpoint kind mode
  for kind in native stale; do
    for mode in append failure; do
      dir=$(make_case "endpoint-snapshot-$kind-$mode"); state="$dir/state"
      printf 'needs-decision [key=first]: first question\n' > "$state/question.status"
      endpoint=$(size_of "$state/question.status")
      (
        export FM_HOME="$dir" FM_STATE_OVERRIDE="$state"
        # shellcheck source=/dev/null # Production modules are linted separately.
        . "$WATCH"
        fm_write_meta "$state/question.meta" 'window=default:wT:pQ' 'backend=herdr' 'kind=ship' 'harness=claude'
        # shellcheck disable=SC2329 # The public endpoint interface supplies a proven death.
        fm_backend_agent_state() { printf 'dead\n'; }
        # shellcheck disable=SC2329 # Observe a real output failure or concurrent append.
        echo() {
          [ "$mode" != failure ] || return 1
          case "${1:-}" in
            'check: endpoint-snapshot'|stale:*) printf 'needs-decision [key=second]: concurrent question\n' >> "$state/question.status" ;;
          esac
          builtin echo "$@"
        }
        if [ "$kind" = native ]; then
          handle_push_transition herdr default "$(fm_transition_record wT:pQ wT '' blocked claude)"
        else
          fm_wake_append stale default:wT:pQ 'stale: endpoint disappeared'
          wake 'check: endpoint-snapshot'
        fi
      ) > "$dir/output"
      if [ "$mode" = failure ]; then
        [ ! -e "$state/.hb-surfaced-question" ] || fail "$kind marked a failed output delivered"
      else
        [ "$(status_presentation_marker_offset "$state/.hb-surfaced-question" "$state/question.status")" = "$endpoint" ] || fail "$kind lost its captured delivery boundary"
      fi
      [ -s "$state/.wake-queue" ] || fail "$kind consumed the owner's pending row"
    done
  done
  pass 'native and endpoint notifications share successful-output snapshot ownership'
}

test_queued_delivery_preserves_branch_owned_status() (
  local dir state FM_HOME FM_STATE_OVERRIDE
  dir=$(make_case delivery-branch); state="$dir/state"
  export FM_HOME="$dir" FM_STATE_OVERRIDE="$state"
  # shellcheck source=/dev/null # Production modules are linted separately.
  . "$WATCH"
  printf 'done: branch result\n' > "$state/branch.status"
  printf 'done: main result\n' > "$state/main.status"
  fm_wake_append signal branch.status 'signal: branch.status'
  fm_wake_append signal main.status 'signal: main.status'
  printf '%s\n' "$(( $(date +%s) - 3600 ))" > "$state/.last-info-summary"
  bash "$ROOT/bin/fm-wake-grant.sh" activate "$$" delivery-test || fail 'branch activation failed'
  bash "$ROOT/bin/fm-wake-grant.sh" publish delivery-test 1 || fail 'branch grant failed'
  (
    wake 'check: main delivery'
  ) > "$dir/output" || fail 'main output failed'
  [ -s "$state/.hb-surfaced-main" ] || fail 'main status was not marked delivered'
  [ ! -e "$state/.hb-surfaced-branch" ] || fail 'main marked a branch-owned status delivered'
  pass 'main delivery leaves the branch-owned heartbeat position alone'
)

test_endpoint_loss_stays_urgent_during_declared_wait() (
  local dir state wait_kind verdict
  # shellcheck source=/dev/null # The daemon is linted separately.
  . "$ROOT/bin/fm-supervise-daemon.sh"
  for wait_kind in paused captain-held; do
    for verdict in dead missing; do
      dir=$(make_supercase "urgent-endpoint-$wait_kind-$verdict"); state="$dir/state"
      printf 'kind=ship\nharness=claude\nwindow=sess:fm-worker\n' > "$state/worker.meta"
      printf '%s: declared wait\n' "$wait_kind" > "$state/worker.status"
      LOG="$dir/daemon.log" FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999999 \
        handle_wake "stale: sess:fm-worker (idle 0s, agent $verdict - endpoint recovery required)" "$state"
      grep -F "agent $verdict" "$state/.subsuper-escalations" >/dev/null \
        || fail "$wait_kind absorbed a real $verdict endpoint failure"
    done
  done
  pass 'actual endpoint loss stays urgent through paused and held declarations'
)

test_endpoint_checks_share_observation_policy() {
  local dir state mode kind expected ordinary_expected
  for mode in alive dead missing pending; do
    for kind in check stale; do
      dir=$(make_case "endpoint-check-$mode-$kind"); state="$dir/state"
      (
        export FM_HOME="$dir" FM_STATE_OVERRIDE="$state"
        # shellcheck source=/dev/null # Production modules are linted separately.
        . "$WATCH"
        printf 'window=test:worker\nkind=ship\nbackend=tmux\nharness=claude\n' > "$state/worker.meta"
        printf 'working: processing a tool result\n' > "$state/worker.status"
        # shellcheck disable=SC2329 # The endpoint interface is deliberately controlled.
        fm_backend_agent_state() { printf '%s\n' "${mode/pending/alive}"; }
        expected=1
        ordinary_expected=0
        if [ "$mode" = pending ]; then
          mkdir -p "$state/worker.inbox"
          printf 'an instruction needs delivery\n' > "$state/worker.inbox/001.msg"
        else
          [ "$mode" = alive ] || ordinary_expected=1
        fi
        [ "$mode" != pending ] || ordinary_expected=1
        watch_event_append "$kind" test:worker 'stale: test:worker (idle 300s, possible wedge, escalation 9)'
        [ "$(fm_wake_actor_pending_count main)" = "$expected" ] || fail "$kind/$mode publication bypassed observation policy"
        # Ordinary historical observations retain the existing decision.
        : > "$state/.wake-queue"
        fm_wake_append "$kind" test:worker 'stale: inherited endpoint observation'
        if main_has_eligible_queued_row; then
          [ "$ordinary_expected" = 1 ] || fail "inherited $kind/$mode row woke"
        else
          [ "$ordinary_expected" = 0 ] || fail "inherited $kind/$mode failure was hidden"
        fi
        watch_event_append check native-transition:test:worker 'stale: test:worker (blocked-on-prompt: native input)'
        main_has_eligible_queued_row || fail 'explicit native human input was hidden'
      ) || fail "endpoint check policy: $kind/$mode"
    done
  done
  dir=$(make_case endpoint-check-completed); state="$dir/state"
  (
    export FM_HOME="$dir" FM_STATE_OVERRIDE="$state"
    # shellcheck source=/dev/null # Production modules are linted separately.
    . "$WATCH"
    printf 'window=test:worker\nkind=ship\nbackend=tmux\nharness=claude\n' > "$state/worker.meta"
    printf 'done: delivered\nnote: receipt recorded\nresolved: bookkeeping complete\n' > "$state/worker.status"
    # shellcheck disable=SC2329 # The endpoint interface is deliberately controlled.
    fm_backend_agent_state() { printf '%s\n' "$verdict"; }
    for verdict in alive dead missing; do
      for kind in check stale; do
        watch_event_append "$kind" test:worker 'stale: test:worker (idle 300s, possible wedge, escalation 9)'
      done
      [ "$(fm_wake_actor_pending_count main)" = 0 ] || fail "a completed $verdict worker escalated a wedge"
      fm_wake_append check test:worker 'stale: test:worker (idle 300s, possible wedge, escalation 9)'
      if main_has_eligible_queued_row; then fail "a completed $verdict worker re-delivered a queued wedge"; fi
      : > "$state/.wake-queue"
    done
  ) || fail 'completed worker wedge policy'
  pass 'enriched wedges escalate while ordinary observations retain their policy'
}

# Exercise both the watcher and the native Stop path, which can offer a
# pending row without waiting for another watcher poll.
test_verified_idle_wait_stale_delivery() (
  local dir window=test:fm-worker reason phase presented=0 enqueued=0 offers=0 rearms=0 output
  dir=$(make_case verified-wait)
  export FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" PATH="$dir/fakebin:$PATH"
  export FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CURRENT_COMMAND=claude
  # shellcheck source=/dev/null # Production modules are linted separately.
  . "$WATCH"
  reason="stale: $window"
  for phase in needs-decision blocked paused captain-held; do
    write_waiting_worker "$dir" "$phase [key=access]: waiting for access" || fail "cannot record $phase"
    watch_event_append stale "$window" "$reason" || fail "cannot observe $phase"
    if [ -s "$FM_WAKE_QUEUE" ]; then enqueued=$((enqueued + 1)); fi
    : > "$FM_WAKE_QUEUE"
    # An older watcher could already have published the observation.
    fm_wake_append stale "$window" "$reason" || fail 'cannot stage inherited stale'
    if main_has_eligible_queued_row; then rearms=$((rearms + 1)); fi
    if fm_wake_stop_delivery_due; then offers=$((offers + 1)); fi
    output=$(fm_wake_delivery_snapshot main) || fail 'native delivery failed'
    if [ -n "$output" ]; then presented=$((presented + 1)); fi
    : > "$FM_WAKE_QUEUE"
  done
  printf 'Idle wait observations: queued=%s rearm=%s Stop=%s native=%s\n' "$enqueued" "$rearms" "$offers" "$presented"
  [ "$enqueued:$rearms:$offers:$presented" = 0:0:0:0 ] || fail 'verified waits reached the primary as stale'
  printf '1\n' > "$STATE/.last-info-summary"
  (watch_info_summary_tick) > "$dir/summary"
  [ ! -s "$dir/summary" ] || fail 'idle observations requested a separate summary turn'

  # A real result beside a now-redundant stale still owns its handling turn.
  fm_wake_append stale "$window" "$reason" || fail 'cannot queue prior observation'
  printf 'done: new report\n' > "$STATE/report.status"
  fm_wake_append signal report.status 'signal: report.status' || fail 'cannot queue independent result'
  main_has_eligible_queued_row || fail 'watcher lost a mixed queue'
  fm_wake_stop_delivery_due || fail 'Stop lost a mixed queue'
  fm_wake_delivery_snapshot main | jq -es 'length == 1 and (.[0].body | contains("done: new report"))' >/dev/null ||
    fail 'the native batch must contain just the independent result'
  bash "$DRAIN" > "$dir/drain" 2> "$dir/err" || fail 'fallback drain failed'
  grep -Fq 'done: new report' "$dir/drain" || fail 'fallback lost the independent result'
  ! grep -Fq "$reason" "$dir/drain" || fail 'fallback delivered the redundant stale'
  pass 'verified idle waits skip stale publication, recovery and native delivery without hiding other work'
)

test_idle_wait_recheck_and_failure() (
  local dir log meta gen boundary window=test:fm-worker
  dir=$(make_case wait-release)
  export FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" PATH="$dir/fakebin:$PATH"
  export FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CURRENT_COMMAND=claude
  # shellcheck source=/dev/null # Production modules are linted separately.
  . "$WATCH"
  log="$STATE/worker.status"; meta="$STATE/worker.meta"
  write_waiting_worker "$dir" 'paused [key=access]: waiting for access' || fail 'cannot arm worker'
  fm_wake_append stale "$window" "stale: $window" || fail 'cannot queue prior observation'
  ! fm_wake_stop_delivery_due || fail 'fresh wait did not hold the queued observation'
  FM_FAKE_TMUX_CURRENT_COMMAND=bash fm_wake_stop_delivery_due || fail 'wait hid a dead agent'
  FM_FAKE_TMUX_WINDOWS=other fm_wake_stop_delivery_due || fail 'wait hid a missing endpoint'
  FM_FAKE_TMUX_CURRENT_COMMAND=unknown fm_wake_stop_delivery_due || fail 'ambiguous liveness qualified as a healthy wait'
  : > "$STATE/worker.inbox/001.msg"
  fm_wake_stop_delivery_due || fail 'unread steering was hidden'
  rm "$STATE/worker.inbox/001.msg"
  bash "$ROOT/bin/fm-busy-event.sh" apply "$STATE" worker idle --current-gen --source claude-hook --event stop-failure ||
    fail 'cannot record a failed stop'
  fm_wake_stop_delivery_due || fail 'wait hid a failed Claude turn'
  gen=$(bash "$ROOT/bin/fm-busy-event.sh" arm "$STATE" worker) || fail 'cannot rearm worker'
  bash "$ROOT/bin/fm-busy-event.sh" apply "$STATE" worker idle --gen "$gen" --source claude-hook --event stop ||
    fail 'cannot stop replacement worker'
  fm_wake_stop_delivery_due || fail 'new busy generation matched old metadata'
  boundary=$(size_of "$log")
  sed '/^busy_gen=/d; /^spawn_gen=/d; /^status_start_bytes=/d' "$meta" > "$dir/new-meta"
  printf 'busy_gen=%s\nspawn_gen=next\nstatus_start_bytes=%s\n' "$gen" "$boundary" >> "$dir/new-meta"
  mv "$dir/new-meta" "$meta"
  printf 'note: resumed the session\n' >> "$log"
  prime_status_seen "$STATE" "$log"
  fm_wake_stop_delivery_due || fail 'a note revived the previous launch wait'
  printf 'paused [key=access]: waiting for access\n' >> "$log"
  fm_wake_stop_delivery_due || fail 'the previous wait silenced a changed declaration before classification'
  prime_status_seen "$STATE" "$log"
  ! fm_wake_stop_delivery_due || fail 'the new declaration was not recognized'
  printf 'resolved [key=access]: access granted\n' >> "$log"
  prime_status_seen "$STATE" "$log"
  fm_wake_stop_delivery_due || fail 'a resolved wait still silenced the worker'
  printf 'paused: waiting until 2000-01-01T00:00:00Z\n' >> "$log"
  prime_status_seen "$STATE" "$log"
  fm_wake_stop_delivery_due || fail 'an expired deadline still silenced the worker'
  printf 'blocked [key=access] [at=%s]: waiting for access\n' "$(( $(date +%s) - 600 ))" >> "$log"
  prime_status_seen "$STATE" "$log"
  FM_PAUSE_RESURFACE_SECS=300 fm_wake_stop_delivery_due || fail 'a due recheck was lost'
  if FM_PAUSE_RESURFACE_SECS=3600 fm_wake_stop_delivery_due; then fail 'a future recheck woke early'; fi
  printf 'failed: new worker fault\n' >> "$log"
  prime_status_seen "$STATE" "$log"
  fm_wake_stop_delivery_due || fail 'wait hid a fresh failure'
  pass 'ordinary stale delivery resumes on changed waits, new launches, deadlines, faults and steering'
)

test_idle_wait_native_activity() (
  local dir n window=fm-remote:wCY:p2
  dir=$(make_case wait-native)
  export FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" FM_HERDR_PAIR_DIR="$dir/pair"
  # shellcheck source=tests/herdr-client-pair-fixture.sh
  . "$ROOT/tests/herdr-client-pair-fixture.sh"
  make_herdr_client_pair "$FM_HERDR_PAIR_DIR"
  export PATH="$FM_HERDR_PAIR_DIR/current:$dir/fakebin:$PATH"
  # shellcheck source=/dev/null # Production modules are linted separately.
  . "$WATCH"
  write_waiting_worker "$dir" 'blocked [key=access]: waiting for access' || fail 'cannot arm worker'
  sed '/^window=/d' "$STATE/worker.meta" > "$dir/meta"
  printf 'window=%s\nbackend=herdr\nendpoint_task_id=worker\nherdr_session=fm-remote\nherdr_workspace_id=wCY\nherdr_tab_id=wCY:t2\nherdr_pane_id=wCY:p2\n' \
    "$window" >> "$dir/meta"
  mv "$dir/meta" "$STATE/worker.meta"
  fm_wake_append stale "$window" "stale: $window" || fail 'cannot queue Herdr observation'
  ! fm_wake_stop_delivery_due || fail 'Herdr wait ignored a healthy worker'
  grep -q 'pane process-info' "$FM_HERDR_PAIR_DIR/current.log" || fail 'Herdr registration alone was trusted'
  # Duplicates may survive an upgrade. The native view owns the queue lock.
  # Probe their shared endpoint once and never inspect another actor's rows.
  for n in 2 3 4; do
    printf '100\t%s\tstale\t%s\tstale: %s\n' "$n" "$window" "$window" >> "$FM_WAKE_QUEUE"
  done
  : > "$FM_HERDR_PAIR_DIR/current.log"
  fm_wake_delivery_snapshot main > "$dir/manifest" || fail 'native wait snapshot failed'
  [ ! -s "$dir/manifest" ] && [ "$(grep -c 'pane process-info' "$FM_HERDR_PAIR_DIR/current.log")" = 1 ] ||
    fail 'one snapshot must sample the worker exactly once'
  bash "$ROOT/bin/fm-wake-grant.sh" activate "$$" wait-test || fail 'cannot activate branch'
  bash "$ROOT/bin/fm-wake-grant.sh" publish wait-test 1 2 3 4 || fail 'cannot grant worker rows'
  : > "$FM_HERDR_PAIR_DIR/current.log"
  fm_wake_delivery_snapshot main > "$dir/manifest" || fail 'reserved wait snapshot failed'
  [ ! -s "$dir/manifest" ] && [ ! -s "$FM_HERDR_PAIR_DIR/current.log" ] ||
    fail 'main probed a reserved worker'
  fm_wake_delivery_snapshot branch > "$dir/manifest" || fail 'branch wait snapshot failed'
  [ ! -s "$dir/manifest" ] && [ "$(grep -c 'pane process-info' "$FM_HERDR_PAIR_DIR/current.log")" = 1 ] ||
    fail 'branch failed to recheck the worker once'
  bash "$ROOT/bin/fm-wake-grant.sh" deactivate "$$" wait-test || fail 'cannot release branch rows'
  printf 'endpoint_task_id=replacement\n' >> "$STATE/worker.meta"
  fm_wake_stop_delivery_due || fail 'conflicting endpoint ownership hid a stale'

  window=test:fm-worker
  export FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CURRENT_COMMAND=codex
  write_waiting_worker "$dir" 'paused: waiting on a report' || fail 'cannot arm Codex worker'
  sed 's/^harness=claude$/harness=codex/' "$STATE/worker.meta" > "$dir/meta"
  mv "$dir/meta" "$STATE/worker.meta"
  export REAL_PYTHON
  REAL_PYTHON=$(command -v python3)
  cat > "$dir/fakebin/python3" <<'PYTHON'
#!/usr/bin/env bash
case "$1" in
  */fm-codex-activity.py)
    if [ "$2" = observe ]; then printf '%s\n' "$OBSERVATION"; else echo 'idle codex-rollout'; fi
    exit 0 ;;
esac
exec "$REAL_PYTHON" "$@"
PYTHON
  chmod +x "$dir/fakebin/python3"
  : > "$FM_WAKE_QUEUE"
  export OBSERVATION='idle codex-runtime'
  fm_wake_append stale "$window" "stale: $window" || fail 'cannot queue Codex observation'
  ! fm_wake_stop_delivery_due || fail 'confirmed idle Codex runtime still woke the primary'
  if OBSERVATION='idle codex-rollout' fm_wake_stop_delivery_due; then fail 'confirmed idle rollout woke'; fi
  OBSERVATION='unknown codex-unverified' fm_wake_stop_delivery_due || fail 'unknown activity silenced a stale'
  OBSERVATION=$'unknown codex-runtime\tcurrent:session:turn\tsystemError\tturn failed' fm_wake_stop_delivery_due ||
    fail 'a Codex failure was mistaken for a successful stop'
  window=fm-remote:wCY:p2
  mkdir -p "$STATE/worker-inventory"
  sed '/^window=/d' "$STATE/worker.meta" > "$dir/meta"
  printf 'window=%s\nbackend=herdr\nendpoint_task_id=worker\nherdr_session=fm-remote\nherdr_workspace_id=wCY\nherdr_tab_id=wCY:t2\nherdr_pane_id=wCY:p2\n' \
    "$window" >> "$dir/meta"
  mv "$dir/meta" "$STATE/worker.meta"
  : > "$FM_WAKE_QUEUE"
  export OBSERVATION='unknown codex-unverified'
  fm_wake_append stale "$window" "stale: $window" || fail 'cannot queue Codex wait'
  local phase entry="$STATE/worker-inventory/worker" verb
  for phase in 'paused: waiting for Firstmate to close this review' 'blocked [key=relay]: waiting on another task'; do
    printf '%s\n' "$phase" > "$STATE/worker.status"
    prime_status_seen "$STATE" "$STATE/worker.status"
    status_line_verb "$phase" verb
    printf '%s\tlaunch\t%s\tpresent\t%s\tterm-1\n' "$(date +%s)" "$window" "$verb" > "$entry"
    ! fm_wake_stop_delivery_due || fail "fresh bound wait requested another turn: $verb"
    fm_wake_row_decide stale "$window" "stale: $window (idle 650s, possible wedge, escalation 2)"
    [ "$FM_WAKE_ROW_STATE" = held ] || fail 'timer noise escaped a known wait'
    OBSERVATION=$'unknown codex-runtime\tcurrent:session:turn\tsystemError\tturn failed' fm_wake_stop_delivery_due ||
      fail 'a current inventory sample obscured a failed turn'
    printf '%s\told\t%s\tpresent\t%s\tterm-1\n' "$(date +%s)" "$window" "$verb" > "$entry"
    fm_wake_stop_delivery_due || fail 'sample from a prior launch was trusted'
    printf '1\tlaunch\t%s\tpresent\t%s\tterm-1\n' "$window" "$verb" > "$entry"
    fm_wake_stop_delivery_due || fail 'an expired sample silenced an uncertain endpoint'
  done
  pass 'Herdr process proof and current Codex turn outcomes govern stale delivery'
)

test_idle_wait_rearm_deadline() (
  local dir state window=test:fm-worker pid round
  dir=$(make_case wait-deadline); state="$dir/state"
  export FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CURRENT_COMMAND=claude
  write_waiting_worker "$dir" 'paused: until 2099-01-01T00:00Z waiting for access' || fail 'cannot arm paused worker'
  date +%s > "$state/.last-info-summary"
  : > "$state/.last-check"
  printf '100\t1\tstale\t%s\tstale: %s\n' "$window" "$window" > "$state/.wake-queue"
  printf 'pending:downtime:waiting\n' > "$state/.watcher-down"
  watch_bg "$state" "$dir/fakebin" "$dir/out" env FM_PAUSE_RESURFACE_SECS=600 FM_OBLIGATION_SECONDS=86400
  pid=$!
  wait_pane_observation "$state" "$pid" || { reap "$pid"; fail "early wake: $(cat "$dir/out")"; }
  [ ! -s "$dir/out" ] || { reap "$pid"; fail 'initial activation delivered a fresh wait'; }
  # No new queue append. A long recheck is now due on that exact row.
  set_mtime "$(( $(date +%s) - 1200 ))" "$state/worker.status"
  for round in 1 2 3; do wait_pane_observation "$state" "$pid" || break; done
  if kill -0 "$pid" 2>/dev/null; then reap "$pid"; fail 'the rearmed watcher missed a due observation'; fi
  wait "$pid" || fail 'watcher failed at the recheck'
  grep -Eq '^(check: rearm-resurface|stale: test:fm-worker)$' "$dir/out" || fail "unexpected recheck: $(cat "$dir/out")"
  [ "$(wc -l < "$state/.wake-queue")" -eq 1 ] || fail 'recheck duplicated or consumed its notice'
  watch_bg "$state" "$dir/fakebin" "$dir/next" env FM_PAUSE_RESURFACE_SECS=600 FM_OBLIGATION_SECONDS=86400 \
    FM_WATCH_HANDLING_SUCCESSOR=1
  pid=$!
  wait_pane_observation "$state" "$pid" || { reap "$pid"; fail "successor repeated the recheck: $(cat "$dir/next")"; }
  reap "$pid"
  [ ! -s "$dir/next" ] || fail 'the handling successor inherited a stale recheck'
  pass 'a previously quiet rearm surfaces a due observation without waiting for unrelated work'
)

test_focused_pane_noise() (
  local dir win=test:fm-worker msg gen queue marker
  dir=$(make_case pane-focus)
  export FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" PATH="$dir/fakebin:$PATH"
  export FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CURRENT_COMMAND=claude
  # shellcheck source=/dev/null
  . "$WATCH"
  queue=$dir/state/.wake-queue
  marker=$dir/state/.pause-general
  write_waiting_worker "$dir" 'done: approved review' || fail 'cannot record a completed worker'
  for msg in "stale: $win" "stale: $win (idle 900s, possible wedge, escalation 4)"; do
    fm_wake_append stale "$win" "$msg" || fail 'queue a pre-upgrade idle observation'
    [ -z "$(fm_wake_delivery_snapshot main)" ] || fail 'finished helper reopened native supervision'
  done
  [ "$(wc -l < "$queue")" -eq 2 ] || fail 'delivery removed unacknowledged history'
  : > "$queue"
  printf 'working: active review\n' >> "$dir/state/worker.status"
  prime_status_seen "$dir/state" "$dir/state/worker.status"
  gen=$(cat "$dir/state/worker.busy-gen")
  bash "$ROOT/bin/fm-busy-event.sh" apply "$dir/state" worker busy --gen "$gen" --source claude-hook --event tool ||
    fail 'cannot publish busy evidence'
  fm_wake_append stale "$win" "stale: $win"
  [ -z "$(fm_wake_delivery_snapshot main)" ] || fail 'a busy worker woke merely for an idle pane'
  FM_FAKE_TMUX_WINDOWS=other fm_wake_stop_delivery_due || fail 'lost live endpoint was hidden'
  printf '100\nReview only\nanother\n' > "$marker"
  [ -z "$(fm_wake_delivery_snapshot main)" ] || fail 'out-of-scope worker got through the final filter'
  mv "$marker" "$dir/former"
  : > "$dir/state/worker.inbox/001.msg"
  fm_wake_stop_delivery_due || fail 'active inbox was silenced'
  : > "$queue"
  printf 'done: review approved\n' >> "$dir/state/worker.status"
  fm_wake_append signal worker.status 'signal: worker.status'
  fm_wake_delivery_snapshot main | jq -es 'length == 1 and (.[0].body|contains("review approved"))' >/dev/null ||
    fail 'a real active completion was hidden'
  pass 'completed and busy panes do not make stale turns; active completions, inbox and endpoint failures survive'
)

test_idle_wait_delivery_cases() {
  test_focused_pane_noise
  test_verified_idle_wait_stale_delivery
  test_idle_wait_recheck_and_failure
  test_idle_wait_native_activity
  test_idle_wait_rearm_deadline
}

test_queued_decision_rechecks_current_state() {
  local dir state FM_HOME FM_STATE_OVERRIDE
  dir=$(make_case queued-decision); state="$dir/state"
  (
    export FM_HOME="$dir" FM_STATE_OVERRIDE="$state"
    # shellcheck source=/dev/null # Production modules are linted separately.
    . "$WATCH"
    printf 'needs-decision [key=color]: choose a color\n' > "$state/a.status"
    fm_wake_append signal a.status "needs-decision: $state/a.status"
    main_has_eligible_queued_row || fail "a current decision was hidden"
    printf 'paused: waiting for the answer\n' >> "$state/a.status"
    main_has_eligible_queued_row || fail "a pause incorrectly closed a keyed decision"
    printf 'resolved [key=color]: use blue\n' >> "$state/a.status"
    main_has_eligible_queued_row && fail "an answered decision woke again"
    printf 'paused: fleet deliberately paused\n' > "$state/b.status"
    fm_wake_append signal b.status "needs-decision: $state/b.status"
    main_has_eligible_queued_row && fail "a legacy pause notification became a decision"
    printf 'failed: compiler error\n' >> "$state/b.status"
    fm_wake_append signal b.status "signal: $state/b.status"
    main_has_eligible_queued_row || fail "a failure was hidden behind informational rows"
  ) || fail "queued decision classification"
  pass "delivery uses live decisions; pauses do not close keyed requests; failures still wake"
}

# The old per-pane reminder tests required the wake storm we now prevent.
# The same declaration is informational across role, activity and posture;
# endpoint recovery and deadline resumption retain their separate tests.
test_declared_waits_share_the_fleet_budget() {
  local variant dir state window key statusf pid kind verb
  for variant in idle busy away secondmate held; do
    dir=$(make_case "batch-wait-$variant"); state="$dir/state"
    window=test:fm-wait; key=test_fm-wait; kind=ship; verb=paused
    [ "$variant" != secondmate ] || kind=secondmate
    case "$variant" in secondmate|held) verb=captain-held ;; esac
    printf 'window=%s\nkind=%s\nharness=claude\nbackend=tmux\n' "$window" "$kind" > "$state/wait.meta"
    statusf="$state/wait.status"
    printf '%s: waiting on an external answer\n' "$verb" > "$statusf"
    set_mtime "$(( $(date +%s) - 1000 ))" "$statusf"
    printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-wait_status"
    printf 'idle while waiting\n' > "$dir/pane.txt"
    printf '%s' "$(hash_text 'idle while waiting')" > "$state/.hash-$key"
    case "$variant" in busy|away) record_claude_busy "$state" wait ;; esac
    if [ "$variant" = away ]; then date +%s > "$state/.afk"; fi
    watch_bg "$state" "$dir/fakebin" "$dir/watch.out" env \
      FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
      FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_PAUSE_RESURFACE_SECS=240
    pid=$!
    wait_pane_observation "$state" "$pid" || { reap "$pid"; fail "$variant declared wait woke individually: $(cat "$dir/watch.out")"; }
    reap "$pid"
    [ ! -s "$dir/watch.out" ] && [ ! -s "$state/.wake-queue" ] || fail "$variant declared wait queued a wake"
    [ -s "$state/.watch-info" ] || fail "$variant declared wait was not batched"
    [ ! -e "$state/.wedge-escalations-$key" ] || fail "$variant declared wait escalated as a wedge"
  done
  pass "idle, busy, away and captain-held waits share one informational rule"
}

# An existing lifecycle owner may deliberately leave the endpoint empty. The
# watcher must not invent a recovery request or mark that absence reported.
# If the owner exits and the endpoint remains gone, the real failure still wakes.
test_owned_lifecycle_gap_is_not_endpoint_failure() (
  local dir state pid window key owner_kind FM_HOME FM_STATE_OVERRIDE STATE
  for owner_kind in control spawn; do
    dir=$(make_case "controlled-gap-$owner_kind"); state="$dir/state"; window=test:fm-owned; key=test_fm-owned
    FM_HOME="$dir"; FM_STATE_OVERRIDE="$state"; STATE="$state"
    export FM_HOME FM_STATE_OVERRIDE STATE
    # shellcheck source=/dev/null # Production libraries are linted separately.
    . "$ROOT/bin/fm-wake-lib.sh"
    printf 'window=%s\nkind=ship\nharness=claude\nbackend=tmux\nbusy_gen=initial\n' "$window" > "$state/owned.meta"
    printf 'working: a controlled operation is in progress\n' > "$state/owned.status"
    prime_status_seen "$state" "$state/owned.status"
    fm_lock_try_acquire "$state/.$owner_kind-owned.lock" || fail 'fixture lifecycle owner could not take its lock'
    watch_bg "$state" "$dir/fakebin" "$dir/watch.out" env \
      FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_FAKE_TMUX_CAPTURE_FAIL_AFTER=0
    pid=$!
    wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "a planned lifecycle gap woke recovery: $(cat "$dir/watch.out")"; }
    [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail 'a controlled gap queued recovery'; }
    [ ! -e "$state/.dead-reported-$key" ] || { reap "$pid"; fail 'a controlled gap was marked reported'; }
    fm_lock_release "$state/.$owner_kind-owned.lock"
    wait_for_exit "$pid" 600 || { reap "$pid"; fail 'an abandoned transition hid the remaining endpoint failure'; }
    grep -F 'agent dead' "$dir/watch.out" >/dev/null || fail 'the genuine failure was not reported after ownership ended'
  done
  pass 'planned lifecycle gaps stay quiet; failure after the owner leaves still wakes'
)

test_completed_worker_waits_for_relay_result() (
  local dir state kind out lock_holder='' i
  trap '[ -z "$lock_holder" ] || { touch "$dir/release"; wait "$lock_holder" || true; }' EXIT
  for kind in control ready relay result; do
    dir=$(make_case "relay-close-$kind"); state="$dir/state"
    mkdir -p "$dir/data/owned/work" "$dir/config"
    printf 'kind=host\nworktree=%s\nwindow=test:fm-owned\nharness=codex\nbackend=tmux\n' "$dir/data/owned/work" > "$state/owned.meta"
    printf 'done: completed\n' > "$state/owned.status"
    case "$kind" in
      control) mkdir "$state/.control-owned.lock"; printf '%s\n' "$$" > "$state/.control-owned.lock/pid" ;;
      ready) touch "$state/owned.relay-ready" ;;
      relay)
        python3 - "$dir/data/owned/relay-request-test" "$dir/ready" "$dir/release" <<'PY' &
import fcntl, pathlib, sys, time
with open(sys.argv[1], 'w') as request:
    fcntl.flock(request, fcntl.LOCK_EX)
    pathlib.Path(sys.argv[2]).touch()
    while not pathlib.Path(sys.argv[3]).exists(): time.sleep(.1)
PY
        lock_holder=$!
        i=0
        while [ ! -e "$dir/ready" ] && [ "$i" -lt 600 ]; do sleep .1; i=$((i + 1)); done
        [ -e "$dir/ready" ] || fail 'relay request lock was not acquired'
        ;;
      result) printf 'working: worker context relay replacement launched\n' > "$state/owned.relay-result" ;;
    esac
    out=$(FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
      PATH="$dir/fakebin:$PATH" bash -c '
        . "$1"
        fm_busy_classify_meta() { printf "idle fixture"; }
        wake() { printf "%s\n" "$1"; }
        worker_completion_tick
      ' _ "$WATCH") || fail "completion check failed: $out"
    [ -e "$state/owned.meta" ] || fail "$kind closed the worker before relay result was handled"
    [ ! -e "$state/.worker-close-refused-owned" ] || fail "$kind attempted teardown before relay result was handled"
    [ -z "$out" ] || fail "$kind woke for an in-flight relay: $out"
    if [ "$kind" = relay ]; then
      touch "$dir/release"
      wait "$lock_holder" || fail 'relay lock holder failed'
      lock_holder=
    fi
  done
  pass 'completion waits for control and its pending relay result'
)

# A finished worker whose close is refused (here the fixture has no project
# identity; live, a scout's follow-ups still unreviewed) waits on its owner,
# not on its pane, so the pass parks it.
test_refused_close_parks_the_finished_worker() (
  local dir state out
  dir=$(make_case refused-close-park); state="$dir/state"
  mkdir -p "$dir/data/owned/work" "$dir/config"
  printf 'kind=scout\nworktree=%s\nwindow=test:fm-owned\nharness=codex\nbackend=tmux\n' "$dir/data/owned/work" > "$state/owned.meta"
  printf 'done: completed\n' > "$state/owned.status"
  # shellcheck disable=SC2016 # The child shell expands its positional arguments.
  out=$(FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
    PATH="$dir/fakebin:$PATH" bash -c '
      . "$1"
      fm_busy_classify_meta() { printf "idle fixture"; }
      worker_wait_park() { printf "parked %s\n" "$1" >> "$FM_HOME/parks"; }
      wake() { printf "%s\n" "$1"; }
      worker_completion_tick
    ' _ "$WATCH") || fail "completion check failed: $out"
  [ -s "$state/.worker-close-refused-owned" ] || fail "the fixture close was not refused: $out"
  grep -qx 'parked owned' "$dir/parks" 2>/dev/null || fail "a refused close left the finished worker's pane open: $out"
  pass 'a refused automatic close parks the finished worker while its owner clears the refusal'
)

# Real incident (10 Dec): a finished worker's close was refused while two of
# its processes were still exiting. The park that follows a refusal runs under
# the watcher that refused, which ended first, and every later pass saw the
# standing refusal and moved on, leaving the pane open for the hour.
test_standing_refusal_still_parks_the_worker() (
  local dir state out now
  dir=$(make_case standing-refusal-park); state="$dir/state"
  mkdir -p "$dir/data/owned/work" "$dir/config"
  printf 'kind=scout\nworktree=%s\nwindow=test:fm-owned\nharness=codex\nbackend=tmux\n' "$dir/data/owned/work" > "$state/owned.meta"
  printf 'done: completed\n' > "$state/owned.status"
  tick() {
    # shellcheck disable=SC2016 # The child shell expands its positional arguments.
    out=$(FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
      PATH="$dir/fakebin:$PATH" bash -c '
        . "$1"
        fm_busy_classify_meta() { printf "idle fixture"; }
        worker_wait_park() { printf "parked %s\n" "$1" >> "$FM_HOME/parks"; }
        wake() { :; }
        worker_completion_tick
      ' _ "$WATCH") || fail "completion check failed: $out"
  }
  tick
  [ -s "$state/.worker-close-refused-owned" ] || fail "the fixture close was not refused: $out"
  rm -f -- "$dir/parks"
  now=$(date +%s)
  set_mtime "$((now - 460))" "$state/owned.meta"; set_mtime "$((now - 460))" "$state/owned.status"
  set_mtime "$((now - 460))" "$dir/data/owned"; set_mtime "$((now - 400))" "$state/.worker-close-owned"
  tick
  [ "$(cat "$state/.worker-close-owned")" = refused ] || fail 'the standing refusal was retried instead of kept'
  grep -qx 'parked owned' "$dir/parks" 2>/dev/null || fail "a standing refusal left the finished worker's pane open: $out"
  pass 'a standing close refusal keeps parking the finished worker'
)

# Real incident (8 Dec): eight finished scouts without a follow-up inventory
# each ran a full teardown every check interval, refused for the same reason
# for up to twelve days. A refusal now stands until a record it was decided on
# changes, or until the hourly recheck for inputs outside those records.
test_refused_close_waits_for_a_changed_input() (
  local dir state out marker now
  dir=$(make_case refused-close-input); state="$dir/state"; marker="$state/.worker-close-owned"
  mkdir -p "$dir/data/owned/work" "$dir/config"
  printf 'kind=scout\nworktree=%s\nwindow=test:fm-owned\nharness=codex\nbackend=tmux\n' "$dir/data/owned/work" > "$state/owned.meta"
  printf 'done: completed\n' > "$state/owned.status"
  tick() {
    # shellcheck disable=SC2016 # The child shell expands its positional arguments.
    out=$(FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
      PATH="$dir/fakebin:$PATH" bash -c '
        . "$1"
        fm_busy_classify_meta() { printf "idle fixture"; }
        worker_wait_park() { :; }
        wake() { :; }
        worker_completion_tick
      ' _ "$WATCH") || fail "completion check failed: $out"
  }
  # Ages every input past the check interval, the marker least of all.
  age_inputs() {  # <marker-age-seconds>
    now=$(date +%s)
    set_mtime "$((now - $1 - 60))" "$state/owned.meta"; set_mtime "$((now - $1 - 60))" "$state/owned.status"
    set_mtime "$((now - $1 - 60))" "$dir/data/owned"; set_mtime "$((now - $1))" "$marker"
    rm -f -- "$state/.worker-close-refused-owned"
  }
  tick
  [ -s "$state/.worker-close-refused-owned" ] || fail "the fixture close was not refused: $out"
  [ "$(cat "$marker")" = refused ] || fail 'the refused attempt was not recorded on its marker'
  age_inputs 400; tick
  [ ! -e "$state/.worker-close-refused-owned" ] || fail 'an unchanged refusal ran teardown again'
  touch "$state/owned.meta"; tick
  [ -s "$state/.worker-close-refused-owned" ] || fail 'a changed task record did not retry the close'
  age_inputs 3700; tick
  [ -s "$state/.worker-close-refused-owned" ] || fail 'the hourly recheck did not retry the close'
  pass 'a refused close is retried when its records change or at the hourly recheck, not every check'
)

# Real incident (8 Dec): nine finished, parked workers stood open, the oldest
# since 20 Nov, each with a status addressed to it after it parked. The close
# waited for the message and the message for a resume that never came. A
# parked worker's stalemate now reaches the primary; a live one is left to its
# inbox ladder.
test_unread_message_of_a_parked_finished_worker_reaches_the_primary() (
  local dir state out
  dir=$(make_case parked-unread); state="$dir/state"
  mkdir -p "$dir/data/owned/work" "$dir/config" "$state/owned.inbox"
  printf 'kind=ship\nworktree=%s\nwindow=test:fm-owned\nharness=codex\nbackend=tmux\n' "$dir/data/owned/work" > "$state/owned.meta"
  printf 'done: ready in branch fm/owned\n' > "$state/owned.status"
  printf 'schema=fm-task-inbox.v1\n--\nTask reviewer sent you this status: accepted\n' > "$state/owned.inbox/001.msg"
  tick() {
    # shellcheck disable=SC2016 # The child shell expands its positional arguments.
    out=$(FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
      PATH="$dir/fakebin:$PATH" bash -c '
        . "$1"
        fm_busy_classify_meta() { printf "idle fixture"; }
        worker_wait_park() { :; }
        watch_obligation_task_waiting() { return 1; }
        wake() { :; }
        worker_completion_tick
      ' _ "$WATCH") || fail "completion check failed: $out"
  }
  tick
  [ ! -e "$state/.obligation-close-owned" ] || fail 'a worker with a live pane was reported instead of rung'
  printf 'park_phase=parked\n' > "$state/owned.parked"
  tick
  [ -f "$state/.obligation-close-owned" ] || fail "the parked stalemate did not reach the primary: $out"
  grep -Fq 'its inbox message 001.msg is unread' "$state/.obligation-close-owned" ||
    fail "the reminder does not name the unread message: $(cat "$state/.obligation-close-owned")"
  [ ! -e "$state/.worker-close-refused-owned" ] || fail 'the close was attempted over an unread message'
  pass 'a finished, parked worker held open by an unread message reaches the primary'
)

# Real incident (8 Dec): with the disk just under its floor, the hourly
# low-disk run measured 1,800 directories to remove 780 KiB, every hour.
test_low_disk_cleanup_repeats_only_after_free_space_falls() (
  local dir state free now started
  dir=$(make_case low-disk-settled); state="$dir/state"
  mkdir -p "$dir/data" "$dir/config"; : > "$dir/data/backlog.md"
  printf 'min-disk-gb 100000\n' > "$dir/config/lane-capacity"
  printf '%s\n' '#!/bin/sh' 'printf "%s\n" "Filesystem 1024-blocks Used Available Capacity Mounted on" "fixture 40000000 30000000 10000000 75% /"' > "$dir/fakebin/df"
  chmod +x "$dir/fakebin/df"
  free=10000000; now=$(date +%s)
  tick() {
    if [ -f "$state/.cleanup-probed" ]; then
      set_mtime "$((now - 120))" "$state/.cleanup-probed"
    fi
    printf '%s\n' "$((now - 7200))" > "$state/.cleanup-low-disk"
    # shellcheck disable=SC2016 # The child shell expands its positional arguments.
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
      PATH="$dir/fakebin:$PATH" FM_CLEANUP_AUTO=0 bash -c '. "$1"; watch_info_record() { :; }; cleanup_tick' _ "$WATCH" ||
      fail 'cleanup probe failed'
    started=0; [ "$(cat "$state/.cleanup-low-disk")" -ge "$now" ] && started=1
  }
  printf '%s %s\n' "$((now - 600))" "$free" > "$state/.cleanup-settled"; tick
  [ "$started" = 0 ] || fail 'a low-disk run repeated with free space unchanged since the last one'
  printf '%s %s\n' "$((now - 600))" "$((free + 2097152))" > "$state/.cleanup-settled"; tick
  [ "$started" = 1 ] || fail 'free space that fell 2 GiB since the last run did not start a new one'
  printf '%s %s\n' "$((now - 90000))" "$free" > "$state/.cleanup-settled"; tick
  [ "$started" = 1 ] || fail 'the daily recheck did not start a low-disk run'
  pass 'a low-disk cleanup repeats when free space falls further or daily, not hourly'
)

# Real incident (8 Dec): the refusal parked each scout, and the park then held
# the close reminder addressed to the primary, so none was ever repeated.
test_parked_refused_close_still_reminds_the_primary() (
  local dir state rc
  dir=$(make_case parked-close-reminder); state="$dir/state"
  printf 'kind=scout\n' > "$state/owned.meta"
  printf 'done: completed\n' > "$state/owned.status"
  printf 'park_phase=parked\n' > "$state/owned.parked"
  rc=0
  # shellcheck disable=SC2016 # The child shell expands its positional arguments.
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data" bash -c '
    . "$1"
    watch_obligation_task_waiting() { return 1; }
    fm_wake_obligation_task_held close-owned owned && exit 3
    fm_wake_obligation_task_held work-owned owned || exit 4
  ' _ "$WATCH" || rc=$?
  [ "$rc" != 3 ] || fail 'the park held the refused-close reminder addressed to the primary'
  [ "$rc" != 4 ] || fail 'the park no longer holds the worker-owned reminder'
  [ "$rc" = 0 ] || fail "hold check failed: $rc"
  pass 'a parked worker still holds its own reminders, not the primary'"'"'s refused close'
)

# Real incident (10 Dec): a worker asked the primary for a fixture, then
# declared waits on its own lint, and those waits held the blocker's reminder.
test_worker_own_wait_does_not_hold_its_blocker() (
  local dir state rc
  dir=$(make_case own-wait-blocker); state="$dir/state"
  printf 'kind=ship\n' > "$state/owned.meta"
  printf '%s\n' 'blocked [key=fixture]: need the primary to supply a fixture' \
    'paused [at=1]: [wait-job=lint] waiting for my own lint' > "$state/owned.status"
  rc=0
  # shellcheck disable=SC2016 # The child shell expands its positional arguments.
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data" bash -c '
    . "$1"
    watch_obligation_task_waiting() { return 1; }
    fm_wake_obligation_task_held status-owned owned && exit 3
    fm_wake_obligation_task_held work-owned owned || exit 4
    printf "%s\n" "paused [key=pausa-capitan]: the captain paused this task" >> "$STATE/owned.status"
    fm_task_notice_paused_seen=" "
    fm_wake_obligation_task_held status-owned owned || exit 5
  ' _ "$WATCH" || rc=$?
  [ "$rc" != 3 ] || fail 'the worker own wait held the blocker addressed to the primary'
  [ "$rc" != 4 ] || fail 'the worker own wait no longer holds its own reminders'
  [ "$rc" != 5 ] || fail 'a captain pause no longer holds the blocker reminder'
  [ "$rc" = 0 ] || fail "hold check failed: $rc"
  pass 'a worker own wait holds its own reminders, not its blocker addressed to the primary'
)

stub_park_scope() {  # <fakebin>
  local fakebin=$1 python
  python=$(type -P python3) || return 1
  {
    cat <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  */fm-worker-processes.py\ park-safe) exit "${FM_TEST_PARK_SAFE:-0}" ;;
esac
SH
    printf 'exec %q "$@"\n' "$python"
  } > "$fakebin/python3" && chmod +x "$fakebin/python3"
}

test_resolved_durable_job_wait_parks_and_resumes() (
  local dir state out
  dir=$(make_case resolved-durable-job); state="$dir/state"
  stub_park_scope "$dir/fakebin" || fail 'could not install the park scope fixture'
  mkdir -p "$state/owned.jobs" "$dir/scripts"
  printf 'kind=scout\nwindow=test:fm-owned\nharness=claude\nbackend=tmux\n' > "$state/owned.meta"
  printf '%s\n' 'working [key=assignment]: Validate the change' \
    'paused [key=relay]: [wait-job=build] Waiting for the build' \
    'resolved [key=relay]: Relay received' > "$state/owned.status"
  printf '{"state":"running","pid":%s}\n' "$$" > "$state/owned.jobs/build.json"
  cat > "$dir/scripts/fm-send.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$2" >> "$FM_HOME/resumes"
rm -f -- "$FM_STATE_OVERRIDE/$1.parked"
SH
  chmod +x "$dir/scripts/fm-send.sh"
  # Keep production status classification and wait dispatch. The endpoint
  # adapter records the park checkpoint and the subsequent resume request.
  # shellcheck disable=SC2016 # Expanded by the inner shell.
  out=$(FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/config" \
    PATH="$dir/fakebin:$PATH" bash -c '
      . "$1"
      fm_busy_classify_meta() { printf "idle fixture"; }
      pause_backlog_hold() { return 1; }
      bash() {
        case "$1 ${3:-}" in
          */fm-control.sh\ park)
            printf "park_phase=parked\npark_keep_jobs=1\npark_wait=%s\n" "$FM_PARK_WAIT_JOB" > "$STATE/$2.parked" ;;
          *) command bash "$@" ;;
        esac
      }
      tick() {
        task_waits_tick || return 1
        wait
      }
      worker_completion_tick || exit 1
      fm_task_parking_confirmed "$STATE/owned.parked" || { echo "active job lost its park"; exit 2; }
      declared="paused [key=other]: Review until 2080-01-01T00:00Z"
      printf "%s\n" "$declared" >> "$STATE/owned.status"
      status_parked_wait_line "$STATE/owned.status" actual
      [ "$actual" = "$declared" ] || { echo "park receipt shadowed a declared pause"; exit 8; }
      printf "%s\n" "resolved [key=other]: Review cleared" >> "$STATE/owned.status"
      ln -s "$SCRIPT_DIR/fm-pause-job.py" "$FM_HOME/scripts/fm-pause-job.py"
      ln -s "$SCRIPT_DIR/fm-watch-inputs.py" "$FM_HOME/scripts/fm-watch-inputs.py"
      watcher_backlog_probe
      SCRIPT_DIR="$FM_HOME/scripts"
      tick || exit 3
      [ ! -e "$FM_HOME/resumes" ] || { echo "live job resumed early"; exit 4; }
      printf "{\042state\042:\042done\042}\n" > "$STATE/owned.jobs/build.json"
      tick || exit 5
      [ ! -e "$STATE/owned.parked" ] && grep -Fq "build" "$FM_HOME/resumes" || exit 6
      tick || exit 7
      [ "$(wc -l < "$FM_HOME/resumes")" -eq 1 ]
    ' _ "$WATCH" 2>&1) || fail "resolved durable job: $out"
  pass 'a running job parks an idle worker past resolution and resumes it once on completion'
)

if [ "${FM_TEST_ONLY:-}" = resolved-durable-job ]; then
  test_resolved_durable_job_wait_parks_and_resumes
  exit $?
fi

# Real incident (8 Dec): two finished workers kept their panes 21 and 31
# minutes after their turns ended, with nothing recorded about why. Extra
# processes in the scope defer the park; the reason is now kept, and a park
# that succeeds later clears it.
test_lingering_processes_name_why_the_worker_stays_open() (
  local dir state out
  dir=$(make_case lingering-processes); state="$dir/state"
  stub_park_scope "$dir/fakebin" || fail 'could not install the park scope fixture'
  mkdir -p "$dir/data/owned/work" "$dir/config"
  printf 'kind=ship\nworktree=%s\nwindow=test:fm-owned\nharness=codex\nbackend=tmux\n' "$dir/data/owned/work" > "$state/owned.meta"
  printf 'done: ready in branch fm/owned\n' > "$state/owned.status"
  # shellcheck disable=SC2016 # The child shell expands its positional arguments.
  park() {
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
      PATH="$dir/fakebin:$PATH" FM_TEST_PARK_SAFE=$1 bash -c '
        . "$1"
        bash() {
          case "$1" in
            */fm-control.sh) printf "%s %s\n" "$2" "$3" >> "$FM_HOME/parks" ;;
            *) command bash "$@" ;;
          esac
        }
        worker_wait_park owned "$(tail -n 1 "$STATE/owned.status")"
      ' _ "$WATCH"
  }
  out=$(park 1 2>&1) || fail "deferred park failed: $out"
  [ ! -e "$dir/parks" ] || fail 'a worker with extra processes was parked'
  grep -qx 'processes beyond the agent are still running' "$state/.worker-kept-owned" 2>/dev/null ||
    fail "a deferred park recorded no reason: $out"
  out=$(park 0 2>&1) || fail "park failed: $out"
  grep -qx 'owned park' "$dir/parks" 2>/dev/null || fail "an idle tree was not parked: $out"
  [ ! -e "$state/.worker-kept-owned" ] || fail 'a parked worker kept its stale reason'
  pass 'a worker whose park waits for its extra processes says so, and the reason clears once it parks'

  rm -f -- "$dir/parks"
  printf 'paused: [wait-pid=%s] waiting for local work until 2099-01-01T00:00Z\n' "$$" > "$state/owned.status"
  out=$(park 0 2>&1) || fail "declared process check failed: $out"
  [ ! -e "$dir/parks" ] || fail 'a dated wait released the pane that owns a declared process'
  printf 'paused: recheck until 2099-01-01T00:00Z\n' > "$state/owned.status"
  out=$(park 0 2>&1) || fail "dated pause check failed: $out"
  grep -qx 'owned park' "$dir/parks" || fail 'a clock-only pause did not park'
  pass 'a timed pause parks an idle worker and preserves one that declares a live PID'
)

# Real incident: a worker reported its result, then a last "working" line,
# and ended its turn. Firstmate reviewed that idle turn; ten minutes later,
# unchanged, the pass parks it under the reviewed-idle cause.
test_reviewed_idle_working_worker_parks() (
  local dir state out
  dir=$(make_case reviewed-idle-working); state="$dir/state"
  stub_park_scope "$dir/fakebin" || fail 'could not install the park scope fixture'
  mkdir -p "$dir/data/owned/work" "$dir/config"
  printf 'kind=host\nworktree=%s\nwindow=test:fm-owned\nharness=codex\nbackend=tmux\n' "$dir/data/owned/work" > "$state/owned.meta"
  printf 'done: ready in branch\nworking: checkpoint unavailable; the ready state is recorded\n' > "$state/owned.status"
  printf 'rev-1\n' > "$state/.idle-reviewed-owned"
  touch -t 202001010000 "$state/.idle-reviewed-owned"
  # shellcheck disable=SC2016 # The child shell expands its positional arguments.
  out=$(FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
    PATH="$dir/fakebin:$PATH" bash -c '
      . "$1"
      fm_busy_classify_meta() { printf "idle fixture"; }
      python3() {
        case "$1 ${2:-}" in
          */fm-worker-message.py\ idle-revision) printf "rev-1\n" ;;
          *) command python3 "$@" ;;
        esac
      }
      bash() {
        case "$1" in
          */fm-control.sh) printf "%s %s reviewed=%s\n" "$2" "$3" "$FM_PARK_REVIEWED_IDLE" >> "$FM_HOME/parks" ;;
          *) command bash "$@" ;;
        esac
      }
      wake() { printf "%s\n" "$1"; }
      worker_completion_tick
    ' _ "$WATCH") || fail "completion check failed: $out"
  grep -qx 'owned park reviewed=rev-1' "$dir/parks" 2>/dev/null || fail "a reviewed idle worker whose last line says working kept its pane: $out"
  printf 'rev-2\n' > "$state/.idle-reviewed-owned"; touch -t 202001010000 "$state/.idle-reviewed-owned"; rm -f -- "$dir/parks"
  # shellcheck disable=SC2016 # The child shell expands its positional arguments.
  out=$(FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
    PATH="$dir/fakebin:$PATH" bash -c '
      . "$1"
      fm_busy_classify_meta() { printf "idle fixture"; }
      python3() {
        case "$1 ${2:-}" in
          */fm-worker-message.py\ idle-revision) printf "rev-1\n" ;;
          *) command python3 "$@" ;;
        esac
      }
      bash() {
        case "$1" in
          */fm-control.sh) printf "%s %s\n" "$2" "$3" >> "$FM_HOME/parks" ;;
          *) command bash "$@" ;;
        esac
      }
      wake() { printf "%s\n" "$1"; }
      worker_completion_tick
    ' _ "$WATCH") || fail "completion check failed: $out"
  [ ! -e "$dir/parks" ] || fail "a review of another turn parked the working worker"
  pass 'a reviewed idle worker parks even when its last line says working'
)

# Real incident replay: a paused worker publishes routine relay progress and a
# turn-end, then the replacement announces success and restores its pause.
# No status asks for action; the old implicit-stop path woke on both phases.
test_context_relay_progress_and_turnends_are_informational() {
  local dir state pid window
  dir=$(make_case relay-turnend); state="$dir/state"; window=test:fm-relay
  printf 'window=%s\nkind=ship\nharness=codex\nbackend=tmux\n' "$window" > "$state/relay.meta"
  printf 'paused: general pause\nworking: context relay handoff requested\n' > "$state/relay.status"
  : > "$state/relay.turn-ended"
  printf 'ordinary idle endpoint\n' > "$dir/pane.txt"
  watch_bg "$state" "$dir/fakebin" "$dir/watch.out" env \
    FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CURRENT_COMMAND=codex FM_FAKE_TMUX_CAPTURE="$dir/pane.txt"
  pid=$!
  wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "routine relay handoff woke: $(cat "$dir/watch.out")"; }
  printf 'working: context relay replacement launched\n' >> "$state/relay.status"
  printf 'working: worker context relay replacement launched\n' > "$state/relay.relay-result"
  printf 'replacement turn\n' >> "$state/relay.turn-ended"
  wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "routine replacement woke: $(cat "$dir/watch.out")"; }
  printf 'paused: general pause restored\n' >> "$state/relay.status"
  wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "restored pause woke: $(cat "$dir/watch.out")"; }
  reap "$pid"
  [ ! -s "$state/.wake-queue" ] || fail "relay progress queued an actionable wake"
  [ -s "$state/.watch-info" ] || fail "relay progress was not recorded for the batch"
  pass "relay progress and turn-ends stay informational without a decision or failure"
}

# Two fleet phases, one paused and one doing routine work. The clock
# advances over poll snapshots; four workers repeatedly report progress,
# stop, and hit their old per-worker pause cadence. Main acknowledges each delivery.
# Information shares one interval, independent of worker count. Actionable
# results, decisions, failures, blockers and direct messages bypass it.
test_actionable_wake_budget() {
  local dir state minute worker phase stamp out deliveries=0 urgent=0 before FM_HOME FM_STATE_OVERRIDE f endpoint ident
  dir=$(make_case wake-budget); state="$dir/state"; out="$dir/deliveries"
  : > "$out"
  (
    export FM_HOME="$dir" FM_STATE_OVERRIDE="$state"
    # shellcheck source=/dev/null # Production modules are linted separately.
    . "$WATCH"
    # shellcheck disable=SC2329 # The sourced watcher uses this simulated clock.
    date() {
      if [ "${1-}" = +%s ]; then printf '%s\n' "$stamp"; else command date "$@"; fi
    }
    for minute in 0 5 10 15 20 30 40 50 60 75 80 85 90 95 110 120 155; do
      stamp=$((1800000000 + minute * 60))
      phase=paused; [ "$minute" -lt 60 ] || phase=working
      before=$(wc -l < "$out" 2>/dev/null || echo 0)
      (
        for worker in a b c d; do
          printf '%s: minute %s\n' "$phase" "$minute" >> "$state/$worker.status"
          if signal_files_actionable "$state/$worker.status"; then
            fm_wake_append signal "$worker.status" "signal: $state/$worker.status"
            wake "signal: $state/$worker.status"
          fi
          while IFS=$'\t' read -r f endpoint ident; do
            [ -n "$f" ] || continue
            fm_wake_status_seen_commit "$state" "$f" "$endpoint" "$ident"
          done <<EOF
$FM_SIGNAL_SURFACE_ENDPOINTS
EOF
          watch_info_record signal "$worker $phase"
          resurface_absorbed "$worker" "$state/.pause-$worker" 999999 "stale: $worker (declared pause)"
        done
        fm_wake_append signal old.turn-ended 'signal: old.turn-ended'
        wake 'signal: old.turn-ended'
        case "$minute" in
          75|80|85|110)
            case "$minute" in
              75) printf 'failed: build needs repair\n' ;;
              80) printf 'needs-decision [key=choice]: choose a route\n' ;;
              85) printf 'blocked [key=access]: missing access\n' ;;
              110) printf 'done: repaired result\n' ;;
            esac >> "$state/result.status"
            signal_files_actionable "$state/result.status" || exit 2
            fm_wake_append signal result.status "signal: $state/result.status"
            wake "signal: $state/result.status"
            ;;
          90|95)
            fm_wake_append check "message-$minute" 'check: captured captain or Lavish message'
            wake 'check: captured message'
            ;;
        esac
        watch_info_record heartbeat healthy
        watch_info_record relay 'replacement launched'
        watch_info_record scheduling 'capacity available'
        watch_info_record maintenance 'disk cleanup reminder'
        watch_info_summary_tick
      ) >> "$out" || exit 2
      # Model the owner's acknowledgement without starting fleet supervision.
      [ "$(wc -l < "$out")" -eq "$before" ] || : > "$state/.wake-queue"
      if [ "$minute" = 60 ]; then
        deliveries=$(wc -l < "$out")
        [ "$deliveries" -le 1 ] || fail "paused fleet exceeded 1 wake/h: $deliveries"
      fi
      case "$minute" in 75|80|85|90|95|110)
        [ "$(wc -l < "$out")" -eq "$((before + 1))" ] || fail "an urgent event was delayed by the informational budget"
        urgent=$((urgent + 1)) ;;
      esac
    done
    deliveries=$(wc -l < "$out")
    [ "$urgent" = 6 ] && [ "$deliveries" -eq 7 ] || fail "timeline must deliver 1 shared batch + 6 actionable events, got $deliveries"
    # The configured debounce cannot shrink below fifteen minutes.
    printf '%s\tsignal\n' "$stamp" > "$state/.watch-info"
    printf '%s\n' "$((stamp - 899))" > "$state/.last-info-summary"
    ( FM_INFO_SUMMARY_SECS=1 watch_info_summary_tick ) >> "$out"
    [ "$(wc -l < "$out")" -eq 7 ] || fail "debounce was shorter than fifteen minutes"
  ) || fail "fleet wake budget regression"
  pass "paused <=1 wake/h; questions, results, failures and direct messages bypass the shared interval"
}

# A due batch made only of repeated upkeep (heartbeat, watcher re-arm, endpoint
# observation) has nothing for the primary to read, so it is dropped silently;
# any other absorbed category still earns the one summary wake.
test_upkeep_only_summary_does_not_wake() {
  local dir state out FM_HOME FM_STATE_OVERRIDE
  dir=$(make_case upkeep-summary); state="$dir/state"; out="$dir/deliveries"
  : > "$out"
  (
    export FM_HOME="$dir" FM_STATE_OVERRIDE="$state"
    # shellcheck source=/dev/null # Production modules are linted separately.
    . "$WATCH"
    printf '%s\n' "$(( $(date +%s) - 7200 ))" > "$state/.last-info-summary"
    watch_info_record heartbeat 'no captain-relevant change'
    watch_info_record recovery 'watcher rearmed'
    watch_info_record lifecycle 'endpoint observation deferred'
    watch_info_summary_tick >> "$out"
    [ ! -s "$out" ] || fail "an upkeep-only batch woke the primary: $(cat "$out")"
    [ ! -s "$state/.watch-info" ] || fail "an upkeep-only batch was not dropped"
    watch_info_record heartbeat 'no captain-relevant change'
    watch_info_record scheduling 'capacity available'
    watch_info_summary_tick >> "$out"
    grep -q 'informational summary: heartbeat=1 scheduling=1' "$out" \
      || fail "a batch with a real observation did not produce its summary: $(cat "$out")"
  ) || fail "upkeep-only summary regression"
  pass "an upkeep-only informational batch is dropped; one with a real observation still wakes once"
}

# A status log only grows: a remote second mate's mirrored parent channel passes a
# megabyte and thousands of keyed decisions. Deciding whether a newly appended
# keyed decision is still open must cost the new span, not the log's lifetime.
# Re-folding the whole log on every such signal made one poll take minutes on a
# main home, so its liveness beacon aged past the guard's grace. Every read this
# classification makes goes through the span-reader seam, so recording those
# reads pins the bound independently of machine speed.
test_keyed_decision_signal_reads_only_the_new_span() {
  local dir state fakebin out status_file reader reads sig prior appended i pid start length
  dir=$(make_case keyed-span-bound); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; reads="$dir/span-reads"; reader="$dir/recording-span-reader"
  status_file="$state/task.status"
  i=0
  while [ "$i" -lt 60 ]; do
    i=$((i + 1))
    printf 'needs-decision [key=q%s]: choose option %s\nresolved [key=q%s]: took the first option\n' "$i" "$i" "$i"
  done > "$status_file"
  sig=$(seen_sig "$status_file"); printf '%s' "$sig" > "$state/.seen-task_status"
  prior=$(size_of "$status_file")
  # The prior cycle represented by .seen also folded its decision history.
  status_open_decisions_incremental "$status_file" >/dev/null || fail 'could not fold prior decision history'
  printf 'needs-decision [key=fresh]: pick the rollout window\nworking: preparing both windows\n' >> "$status_file"
  appended=$(( $(size_of "$status_file") - prior ))
  cat > "$reader" <<'SH'
#!/usr/bin/env bash
printf '%s\t%s\n' "$2" "$3" >> "$FM_TEST_SPAN_READS"
exec perl -e 'open my $f, "<", $ARGV[0] or exit 1; seek $f, $ARGV[1], 0 or exit 1; defined(read $f, my $b, $ARGV[2]) or exit 1; print $b or exit 1' "$1" "$2" "$3"
SH
  chmod +x "$reader"
  export FM_STATUS_SPAN_READER="$reader" FM_TEST_SPAN_READS="$reads"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_due_delivery "$state" "$pid" 600 \
    || { reap "$pid"; fail "watcher did not surface a keyed decision appended to a long decision history"; }
  unset FM_STATUS_SPAN_READER FM_TEST_SPAN_READS
  grep -F "$(printf 'signal\ttask.status\tneeds-decision:')" "$state/.wake-queue" >/dev/null \
    || fail "the still-open keyed decision was not queued as a needs-decision: $(cat "$state/.wake-queue")"
  [ -s "$reads" ] || fail "the classification made no read through the span reader, so the bound was not exercised"
  while IFS=$(printf '\t') read -r start length; do
    [ "$start" -ge "$prior" ] && [ "$length" -le "$appended" ] \
      || fail "classifying a ${appended}-byte span read ${length} bytes from offset ${start} of a ${prior}-byte history"
  done < "$reads"
  pass "a keyed decision signal reads only the newly appended span, not the whole log"
}

# The captain-reported completion shape of the same masking, end to end.
test_release_completion_survives_a_later_routine_append() {
  local dir state fakebin out drain_out status_file sig pid
  dir=$(make_case release-masked); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  status_file="$state/task.status"
  printf 'working: publishing\n' > "$status_file"
  sig=$(seen_sig "$status_file"); printf '%s' "$sig" > "$state/.seen-task_status"
  printf 'done: release 1.4.0 published and installed\nworking: cleaning the build dir\n' >> "$status_file"
  export FM_FAKE_CREW_STATE='state: working · source: pane · harness busy'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_due_delivery "$state" "$pid" 600 \
    || { reap "$pid"; fail "watcher absorbed a release/install completion hidden behind later cleanup chatter"; }
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the masked completion failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$status_file" >/dev/null \
    || fail "the masked completion was not queued"
  unset FM_FAKE_CREW_STATE
  pass "a finished release reported before routine cleanup chatter is still surfaced"
}

# The other direction: the fix must not turn ordinary progress into wakes.
test_routine_appends_after_a_classified_event_stay_absorbed() {
  local dir state fakebin out status_file sig pid
  dir=$(make_case actionable-classified); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  status_file="$state/task.status"
  # The decision is BEHIND the classified position, so only the new routine line
  # is in the span. A supervisor that re-read the whole log would wake again here.
  printf 'working: setup\nneeds-decision: pick A or B\n' > "$status_file"
  sig=$(seen_sig "$status_file"); printf '%s' "$sig" > "$state/.seen-task_status"
  printf 'working: still tidying the branch\n' >> "$status_file"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "watcher re-surfaced a decision it had already classified: $(cat "$out")"
  fi
  [ ! -s "$state/.wake-queue" ] || fail "a routine append after a classified decision enqueued a wake"
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "a routine append after an already-classified event is absorbed (no re-wake)"
}

test_unreadable_status_reports_once_per_file_state() {
  local dir state fakebin out status_file target marker sig pid
  dir=$(make_case unreadable-status); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; status_file="$state/task.status"; target="$dir/missing-status-target"
  ln -s "$target" "$status_file"
  marker="$state/.seen-task_status"

  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 600 || { reap "$pid"; fail "a dangling status symlink was not reported"; }
  grep -Fx "signal: $status_file" "$out" >/dev/null \
    || fail "a dangling status symlink did not use the immediate signal path: $(cat "$out")"
  sig=$(status_observed_signature "$status_file")
  status_presentation_marker_reported_matches "$marker" "$sig" \
    || fail "the unreadable status report did not advance its wake signature"
  [ "$(status_presentation_marker_offset "$marker" "$status_file")" = 0 ] \
    || fail "the unreadable status report advanced its classification position"
  ack_stopped_cycle "$state" || fail "could not acknowledge the first unreadable-status wake"
  touch "$state/.last-check" "$state/.last-heartbeat"

  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_poll_cycle "$state" "$pid" \
    || { reap "$pid"; fail "an unchanged unreadable status reported again after restart: $(cat "$out")"; }
  reap "$pid"

  printf 'blocked: changed target state with a longer path\n' > "$dir/status-target-two-longer"
  ln -snf "$dir/status-target-two-longer" "$status_file"
  target="$dir/status-target-two-longer"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 600 || { reap "$pid"; fail "a changed unreadable status did not report again"; }
  [ "$(status_presentation_marker_offset "$marker" "$status_file")" = 0 ] \
    || fail "a changed unreadable status advanced its classification position"
  ack_stopped_cycle "$state" || fail "could not acknowledge the changed unreadable-status wake"

  rm -f "$status_file"
  cp "$target" "$status_file"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 600 || { reap "$pid"; fail "a readable replacement did not surface preserved content"; }
  [ "$(status_presentation_marker_offset "$marker" "$status_file")" = "$(size_of "$status_file")" ] \
    || fail "readable recovery did not classify content written before the failure"
  pass "unreadable status reports are bounded without advancing classification"
}

test_permission_recovery_surfaces_preserved_status() {
  local dir state fakebin out status_file marker before_ident after_ident pid
  dir=$(make_case permission-recovery); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; status_file="$state/task.status"; marker="$state/.seen-task_status"
  printf 'blocked: release approval required\nworking: preserving context\n' > "$status_file"
  before_ident=$(_fm_open_decisions_file_ident "$status_file")
  chmod 000 "$status_file"
  if [ -r "$status_file" ]; then
    chmod 600 "$status_file"
    pass "permission recovery skipped because permissions cannot deny reads"
    return
  fi

  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 600 || { reap "$pid"; chmod 600 "$status_file"; fail "an unreadable regular status was not reported"; }
  [ "$(status_presentation_marker_offset "$marker" "$status_file")" = 0 ] \
    || { chmod 600 "$status_file"; fail "an unreadable regular status advanced its classification position"; }
  ack_stopped_cycle "$state" || { chmod 600 "$status_file"; fail "could not acknowledge the unreadable regular-status wake"; }
  touch "$state/.last-check" "$state/.last-heartbeat"

  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_poll_cycle "$state" "$pid" \
    || { reap "$pid"; chmod 600 "$status_file"; fail "an unchanged unreadable regular status reported again"; }

  chmod 600 "$status_file"
  after_ident=$(_fm_open_decisions_file_ident "$status_file")
  [ "$after_ident" = "$before_ident" ] || { reap "$pid"; fail "the permission-only recovery changed file identity"; }
  wait_for_exit "$pid" 600 || { reap "$pid"; fail "readability recovery did not surface preserved content"; }
  grep -Fx "signal: $status_file" "$out" >/dev/null \
    || fail "readability recovery did not use the actionable signal path: $(cat "$out")"
  [ "$(status_presentation_marker_offset "$marker" "$status_file")" = "$(size_of "$status_file")" ] \
    || fail "readability recovery did not classify from the unadvanced position"
  pass "permission recovery surfaces content from the unadvanced position"
}

test_classified_terminal_stale_absorbed() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case terminal-stale); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-done"
  printf 'finished, awaiting review' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/done.meta"
  printf 'done: PR https://example.test/pr/3\n' > "$state/done.status"
  sig=$(seen_sig "$state/done.status"); printf '%s' "$sig" > "$state/.seen-done_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "finished, awaiting review")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_pane_observation "$state" "$pid"; then
    reap "$pid"; fail "an already-classified terminal status re-woke through pane staleness: $(cat "$out")"
  fi
  [ ! -s "$out" ] || { reap "$pid"; fail "classified terminal status printed a stale wake"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "classified terminal status queued a stale wake"; }
  reap "$pid"
  pass "an already-classified terminal status stays quiet on a stale pane"
}

# fc6fe65f suppresses already-classified terminal panes; 65d5e7c2 restores
# live working-pane escalation while explicitly keeping terminal panes quiet.
# An active validation run therefore does not reopen an old terminal event.
test_classified_terminal_status_with_active_run_stays_quiet() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case terminal-stale-overridden); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-validating"
  printf 'no-mistakes axi run: validating...' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/validating.meta"
  # The crew reported done BEFORE firstmate triggered no-mistakes validation;
  # this line never gets superseded by a newer status-log entry while the
  # pipeline itself runs.
  printf 'done: implementation complete, ready to validate\n' > "$state/validating.status"
  sig=$(seen_sig "$state/validating.status"); printf '%s' "$sig" > "$state/.seen-validating_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "no-mistakes axi run: validating...")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  # Phase A: positive agent and execution evidence must not re-open the result.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_pane_observation "$state" "$pid"; then
    reap "$pid"; fail "watcher exited for a stale terminal-looking status the run-step overrides (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "the overridden stale terminal status printed a wake reason during absorb"
  [ ! -s "$state/.wake-queue" ] || fail "the overridden stale terminal status enqueued a wake during absorb"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor not advanced on absorb"
  [ ! -e "$state/.stale-since-$key" ] || fail "a classified terminal pane opened a wedge timer"
  [ ! -e "$state/.hb-surfaced-validating" ] || fail "an absorbed wake must not mark the status line as surfaced"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional phase-A watcher stop"

  # Phase B: an old timer from a prior working interval must be discarded.
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_pane_observation "$state" "$pid"; then
    reap "$pid"; fail "an old wedge timer re-opened a classified terminal event: $(cat "$out")"
  fi
  [ ! -s "$out" ] || { reap "$pid"; fail "an old terminal pane printed a wedge wake"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "an old terminal pane queued a wedge wake"; }
  [ ! -e "$state/.stale-since-$key" ] || { reap "$pid"; fail "an old terminal pane retained its wedge timer"; }
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "a classified terminal event stays quiet during an active run and retires an old wedge timer"
}

# --- non-terminal stale, crew provably working: absorbed, then wedge-escalated ---
# A provably-working crew (an actively-running pipeline) legitimately sits on a
# static pane (e.g. waiting on CI), so a non-terminal stale is absorbed and only
# the wedge timer eventually escalates it - the low-churn behavior preserved.

test_nonterminal_stale_provably_working_absorbed_then_escalated() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid
  dir=$(make_case nonterminal-stale-working); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-quiet"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/quiet.meta"
  # Non-terminal status, and prime .seen-* so the signal scan does not pre-empt
  # the stale path.
  printf 'working: still compiling\n' > "$state/quiet.status"
  sig=$(seen_sig "$state/quiet.status"); printf '%s' "$sig" > "$state/.seen-quiet_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # The crew's pipeline is actively running: a static pane is normal (waiting on CI).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · ci running'

  # Phase A: a high escalation threshold means the first sighting is absorbed.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_pane_observation "$state" "$pid"; then
    reap "$pid"; fail "watcher exited for a fresh provably-working non-terminal stale (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "fresh provably-working stale printed a wake reason during absorb"
  [ ! -s "$state/.wake-queue" ] || fail "fresh provably-working stale enqueued a wake during absorb"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor not advanced on absorb"
  [ -s "$state/.stale-since-$key" ] || fail "stale-since escalation timer was not recorded on absorb"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional phase-A watcher stop"

  # Phase B: backdate the idle timer past the threshold; the next run escalates.
  # (The subsequent-sight timer path does not re-read the crew state.)
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  mkdir -p "$state/quiet.inbox/handled"
  printf 'pending instruction\n' > "$state/quiet.inbox/001.msg"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_TASK_INBOX_GRACE_SECS=999999 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 600 || fail "watcher did not escalate a provably-working non-terminal stale past the threshold"
  grep -F "stale: $window" "$out" >/dev/null || fail "escalation did not print a stale wake"
  grep -F "possible wedge" "$out" >/dev/null || fail "escalation did not flag a possible wedge"
  [ ! -e "$state/.stale-since-$key" ] || fail "stale-since timer was not cleared after escalation"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the wedge escalation failed"
  awk -F '\t' -v key="$window" '$3 == "check" && $4 == key && $5 ~ /possible wedge, escalation/ { found=1 } END { exit !found }' "$drain_out" \
    || fail "wedge escalation was not queued"
  pass "provably-working non-terminal stale is absorbed on first sight, then wedge-escalated past the threshold"
}

# --- non-terminal stale, crew NOT provably working: surfaced immediately ------
# The key requirement: a crew with no running pipeline that has gone quiet (and is
# not busy) has stopped - it may be done via interactive menus, waiting, or wedged.
# It must surface at once, never wait out the wedge timer, so these users (a
# non-no-mistakes crew, or any crew with no running pipeline) are never left hanging.

test_nonterminal_stale_not_working_surfaced() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid
  dir=$(make_case nonterminal-stale-stopped); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-stopped"
  printf 'idle prompt, finished' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/stopped.meta"
  # Non-terminal status (the crew never wrote a captain-relevant verb), .seen-*
  # primed so the signal scan does not pre-empt the stale path.
  printf 'working: implementing\n' > "$state/stopped.status"
  sig=$(seen_sig "$state/stopped.status"); printf '%s' "$sig" > "$state/.seen-stopped_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle prompt, finished")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # No running pipeline; the pane is idle. NOT provably working.
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'
  mkdir -p "$state/stopped.inbox/handled"
  printf 'pending instruction\n' > "$state/stopped.inbox/001.msg"

  # Even with a high wedge threshold, a not-provably-working stale surfaces at once.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_TASK_INBOX_GRACE_SECS=999999 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 600 || fail "watcher did not surface a not-provably-working non-terminal stale at once"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "watcher did not print the immediate stale wake"
  grep -F "possible wedge" "$out" >/dev/null && fail "an immediate stopped-crew stale was mislabeled a wedge"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor was not advanced on surface"
  [ ! -e "$state/.stale-since-$key" ] || fail "stale-since timer should not be set when surfacing immediately"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the immediate stale failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "immediate stale wake was not queued"
  pass "a not-provably-working non-terminal stale is surfaced immediately (never left to wait out the timer)"
}

# --- non-terminal stale, crew DECLARED a pause: absorbed, re-surfaced on a long
#     cadence, never wedge-escalated ------------------------------------------
# The live 2026-07-09/10 case: a crew intentionally held awaiting an upstream tool
# release (paused: ...) whose idle pane tripped repeated possible-wedge escalations
# all day. With the paused verb, its stale is absorbed like a working crew but never
# uses the wedge timer; it re-surfaces once past PAUSE_RESURFACE_SECS (anchored on
# the pause's own status-file age, so a churny idle pane cannot reset the cadence)
# for a recheck, so a forgotten pause cannot rot invisibly.


# Own background work is a declared wait using the same existing paused verb.
# d845c845 names the idle-without-deadline condition on its first and later alerts.
# The backend/current-state fixtures are not live-harness evidence.
# fafce3c8 removed Grok's rendered idle fallback; use the supported Claude
# lifecycle event as idle evidence in this wait fixture.


# A captain-held crew can leave a stable backend endpoint after its agent exits.
# fm-crew-state then authoritatively reports stopped rather than paused, but the
# confirmed-dead agent plus the declared wait or captain-held transfer must retain
# bounded pause handling.
# A still-live agent under a fresh classified declaration is the disconfirming
# case: it stays quiet and retires the prior working interval's wedge timer.


# A dead worker reaches handle_paused_stale rather than the live fallback above.
# When one declared wait directly replaces another, the existing
# throttle belongs to the old declaration and must not suppress the new wait's
# first inspection merely because its timestamp is still young.


# --- work the captain is already holding: pane churn must not re-alarm -------
# The other record of a legitimate wait. The declared-wait bound in fm-watch-triage-wedge.test.sh reads the
# status LINE, and a delivered task's line stays `done: PR ...` while the wait
# itself lives in the BACKLOG, written there by bin/fm-captain-hold.sh. No line
# predicate can see that record, so both stale alarms - the captain-relevant one
# and the inconclusive one - re-fired on every new pane hash for as long as the
# captain was deciding, which is the 2026-09 loop observed on delivered work
# awaiting their merge word.
# Pinned here, in both directions: while the call stands the first sight still
# alarms, further sights of the SAME call and status-log state are absorbed, and
# a new pane hash after the window's end alarms once more; and the identical
# fixture WITHOUT the hold keeps alarming on every hash, because a bound that
# swallowed an unheld delivery or blocker would be worse than the churn it removes.
#
# The backlog is real rather than a fixture file: bin/fm-captain-hold.sh is the
# only writer of a hold and tasks-axi the only reader, so a hand-written row
# would pin this test's idea of a hold instead of the one the watcher consults.
#
# Cost: every case below drives churn through ONE watcher process rather than
# relaunching per pane change. Watcher startup dominates a round here, and an
# absorbing watcher stays in its poll loop across churn in production anyway, so
# the cheaper shape is also the more faithful one.

# The window key every hold fixture uses, derived the way fm-watch.sh derives it.
hold_key() {
  printf '%s' test:fm-held-merge | tr ':/.' '___'
}

make_hold_home() {  # <name> <status-line> <hold|nohold>
  local name=$1 line=$2 hold=$3 dir state
  dir=$(make_case "$name"); state="$dir/state"
  mkdir -p "$dir/data" "$dir/config"
  fm_test_tasks_toml "$dir/.tasks.toml" || return 1
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$dir/data/backlog.md"
  (cd "$dir" && tasks-axi add held-merge 'delivered work' --file data/backlog.md) >/dev/null 2>&1 \
    || return 1
  if [ "$hold" = hold ]; then
    run_hold "$dir" hold held-merge "${FM_TEST_CALL[@]}" --reason 'awaiting the captain on the merge' || return 1
  fi
  printf 'window=test:fm-held-merge\nkind=ship\nharness=claude\nbackend=tmux\n' \
    > "$state/held-merge.meta"
  printf '%s\n' "$line" > "$state/held-merge.status"
  # An old status line is no progress evidence, so an unheld alarm is not bounded
  # by the unknown-but-alive recency rule; only the captain call may bound it.
  set_mtime "$(( $(date +%s) - 3600 ))" "$state/held-merge.status"
  printf '%s' "$(seen_sig "$state/held-merge.status")" > "$state/.seen-held-merge_status"
  mkdir -p "$state/held-merge.inbox/handled"
  printf 'pending instruction\n' > "$state/held-merge.inbox/001.msg"
  printf '%s\n' "$dir"
}

# Launch one watcher against a hold fixture, armed the way parked_watch_round
# arms one, plus the home the backlog read resolves against. A live agent and
# pending instruction isolate the call's bound from the independent dead-agent
# once-only alert. The pid lands in HOLD_WATCH_PID rather than on
# stdout: a command substitution would background the watcher inside a subshell,
# leaving the caller unable to wait on or reap its own watcher.
HOLD_WATCH_PID=
hold_watch_launch() {  # <dir> <out> <capture>
  local dir=$1 out=$2 capture=$3
  PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW=test:fm-held-merge \
    FM_FAKE_TMUX_CAPTURE="$capture" FM_FAKE_TMUX_CURRENT_COMMAND=claude \
    FM_FAKE_CREW_STATE='state: stopped · source: pane · bare shell' \
    FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_HOME="$dir" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_STATE_OVERRIDE="$dir/state" FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
    FM_PAUSE_RESURFACE_SECS="${FM_HOLD_PAUSE_RESURFACE_SECS:-999}" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_TASK_INBOX_GRACE_SECS=999999 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" 2>&1 &
  HOLD_WATCH_PID=$!
}

# One sighting that must surface and exit the cycle.
hold_watch_surface() {  # <dir> <out> <capture> <pane-text>
  local dir=$1 out=$2 capture=$3 text=$4
  printf '%s\n' "$text" > "$capture"
  hold_watch_launch "$dir" "$out" "$capture"
  wait_for_exit "$HOLD_WATCH_PID" "$((FM_TEST_STUB_MAX_BLOCK_SECONDS * 10))" || { reap "$HOLD_WATCH_PID"; return 1; }
  return 0
}

# <count> successive pane changes driven through ONE watcher, each given three
# poll cycles: one to see the new hash, one to count it stable and classify, one
# to prove the classification held. The watcher must stay in the loop throughout.
hold_watch_churn() {  # <dir> <out> <capture> <label> <count>
  local dir=$1 out=$2 capture=$3 label=$4 count=$5 i=1 c
  local state="$dir/state"
  printf '%s 0\n' "$label" > "$capture"
  hold_watch_launch "$dir" "$out" "$capture"
  while [ "$i" -le "$count" ]; do
    printf '%s %s\n' "$label" "$i" > "$capture"
    c=0
    while [ "$c" -lt 3 ]; do
      wait_poll_cycle "$state" "$HOLD_WATCH_PID" 300 \
        || { reap "$HOLD_WATCH_PID"; return 1; }
      c=$((c + 1))
    done
    i=$((i + 1))
  done
  reap "$HOLD_WATCH_PID"
  return 0
}

hold_stale_wakes() {  # <state>
  awk -F '\t' '$3 == "stale" && $4 == "test:fm-held-merge" { n++ } END { print n + 0 }' \
    "$1/.wake-queue" 2>/dev/null || echo 0
}

# Classified terminal states are quiet (covered above). Exercise the hold bound
# on the non-terminal path where a stale observation can still be surfaced.
test_open_captain_call_bounds_stale_churn() {
  local spec name line dir state out capture throttle wakes
  command -v tasks-axi >/dev/null 2>&1 \
    || { echo "skip: tasks-axi not found (captain-hold stale bound)"; return 0; }
  # shellcheck disable=SC2041  # one fixture today; the loop keeps the table shape
  for spec in \
    'held-worker-line|working: still tidying the branch'
  do
    name=${spec%%|*}; line=${spec#*|}
    dir=$(make_hold_home "$name" "$line" hold) \
      || fail "[$name] could not build a captain-held backlog fixture"
    state="$dir/state"; out="$dir/watch.out"; capture="$dir/pane.txt"
    throttle="$state/.paused-resurfaced-$(hold_key)"

    # First sight still alarms: the call bounds repetition, never the first look.
    hold_watch_surface "$dir" "$out" "$capture" 'idle, elapsed 1s' \
      || fail "[$name] first sight of held work did not surface: output=$(cat "$out") triage=$(cat "$state/.watch-triage.log" 2>/dev/null)"
    wakes=$(hold_stale_wakes "$state")
    [ "$wakes" -eq 1 ] || fail "[$name] first sight produced $wakes wakes instead of one"
    ack_stopped_cycle "$state" || fail "[$name] could not acknowledge the first surface"

    # The pane churns while the SAME call stands. Every one of these alarmed.
    hold_watch_churn "$dir" "$out" "$capture" 'idle, tick' 2 \
      || fail "[$name] watcher exited during pane churn instead of supervising through it: $(cat "$out")"
    wakes=$(hold_stale_wakes "$state")
    [ "$wakes" -eq 0 ] \
      || fail "[$name] pane churn re-alarmed held work $wakes time(s) inside the re-surface window"

    # After the window ends, the next new pane hash re-surfaces held work exactly
    # once, so a forgotten call on a churning pane cannot hide behind the bound.
    [ -e "$throttle" ] || fail "[$name] the absorbed churn recorded no re-surface cadence to elapse"
    set_mtime "$(( $(date +%s) - 5000 ))" "$throttle"
    hold_watch_surface "$dir" "$out" "$capture" 'idle, elapsed 9s' \
      || fail "[$name] held work did not re-surface once its re-surface window elapsed: output=$(cat "$out") triage=$(cat "$state/.watch-triage.log" 2>/dev/null) queue=$(cat "$state/.wake-queue" 2>/dev/null)"
    wakes=$(hold_stale_wakes "$state")
    [ "$wakes" -eq 1 ] \
      || fail "[$name] elapsed re-surface window produced $wakes wakes instead of one"
  done
  pass "work under an open captain call surfaces once, absorbs pane churn, then re-surfaces when the window elapses"
}



# The other half of the same bound, and the one that decides whether widening the
# wait was safe: the identical fixtures with NO hold must keep alarming on every
# new hash, on both branches.
test_stale_churn_without_a_captain_call_still_alarms() {
  local spec name line dir state out capture round wakes
  command -v tasks-axi >/dev/null 2>&1 \
    || { echo "skip: tasks-axi not found (unheld stale alarm)"; return 0; }
  # shellcheck disable=SC2041  # one fixture today; the loop keeps the table shape
  for spec in \
    'unheld-worker-line|working: still tidying the branch'
  do
    name=${spec%%|*}; line=${spec#*|}
    dir=$(make_hold_home "$name" "$line" nohold) \
      || fail "[$name] could not build an unheld backlog fixture"
    state="$dir/state"; out="$dir/watch.out"; capture="$dir/pane.txt"
    round=1
    while [ "$round" -le 2 ]; do
      hold_watch_surface "$dir" "$out" "$capture" "idle, elapsed ${round}s" \
        || fail "[$name] an unheld stale window stopped alarming on round $round"
      wakes=$(hold_stale_wakes "$state")
      [ "$wakes" -eq 1 ] \
        || fail "[$name] round $round produced $wakes wakes instead of one"
      ack_stopped_cycle "$state" || fail "[$name] could not acknowledge round $round"
      round=$((round + 1))
    done
  done
  pass "a stale window with no open captain call keeps alarming on every new hash"
}


# The cadence marker may never outlive the wake it claims to record. Recording it
# before publishing the durable wake turned a delayed alarm into a lost one: the
# append fails, the watcher exits with nothing queued, and the next sighting
# reads that fresh marker and absorbs the retry. An unwritable queue is the real
# failure, so it is the one this drives.
test_failed_wake_append_does_not_arm_the_captain_hold_throttle() {
  local dir state out capture wakes rc
  command -v tasks-axi >/dev/null 2>&1 \
    || { echo "skip: tasks-axi not found (failed wake append)"; return 0; }
  dir=$(make_hold_home append-failure 'working: still tidying the branch' hold) \
    || fail "could not build a captain-held backlog fixture"
  state="$dir/state"; out="$dir/watch.out"; capture="$dir/pane.txt"

  # A directory where the queue file belongs: every append fails, whatever the
  # caller does, so the watcher cannot publish the wake it just decided to send.
  # Its exit code is read directly here because a refusing watcher exits NON-zero,
  # which is the correct outcome and not the "surfaced" one hold_watch_surface means.
  rm -f "$state/.wake-queue"
  mkdir -p "$state/.wake-queue"
  printf 'idle, elapsed 1s\n' > "$capture"
  hold_watch_launch "$dir" "$out" "$capture"
  wait_for_exit "$HOLD_WATCH_PID" "$((FM_TEST_STUB_MAX_BLOCK_SECONDS * 10))"
  rc=$?
  rmdir "$state/.wake-queue"
  [ "$rc" -ne 124 ] || fail "the watcher did not exit when its durable queue could not be written"
  [ "$rc" -ne 0 ] || fail "the watcher reported success despite an unwritable durable queue"
  [ -e "$state/.paused-resurfaced-$(hold_key)" ] \
    && fail "a wake that never reached the durable queue still armed the re-surface throttle"

  # The retry must alarm: nothing was ever delivered, so nothing may be absorbed.
  hold_watch_surface "$dir" "$out" "$capture" 'idle, elapsed 2s' \
    || fail "the retry after a failed wake append was absorbed instead of alarming"
  wakes=$(hold_stale_wakes "$state")
  [ "$wakes" -eq 1 ] \
    || fail "the retry after a failed wake append produced $wakes wakes instead of one"
  pass "a wake that never reached the durable queue arms no re-surface throttle"
}

# The task id is not the captain call. A task can be answered with `--release`
# and held again as a genuinely different call with NO status append, and binding
# the throttle to the status-log signature alone let the second call inherit the
# first one's silence and absorbed its first sight. That is the one alarm this
# bound must never swallow: a delivery announced twice is noise, but a decision
# waiting on the captain that is never surfaced is invisible.
# Measured at base c499f84 this fixture alarms on every sighting, so the
# suppression was introduced by the bound itself rather than pre-existing.
test_reheld_captain_call_starts_its_own_resurface_window() {
  local dir state out capture wakes
  command -v tasks-axi >/dev/null 2>&1 \
    || { echo "skip: tasks-axi not found (re-held captain call)"; return 0; }
  dir=$(make_hold_home reheld-call 'working: still tidying the branch' hold) \
    || fail "could not build a captain-held backlog fixture"
  state="$dir/state"; out="$dir/watch.out"; capture="$dir/pane.txt"

  hold_watch_surface "$dir" "$out" "$capture" 'idle, elapsed 1s' \
    || fail "first sight of the first captain call did not surface"
  ack_stopped_cycle "$state" || fail "could not acknowledge the first call's surface"
  hold_watch_churn "$dir" "$out" "$capture" 'idle, tick' 1 \
    || fail "the first call's churn was not absorbed"
  [ "$(hold_stale_wakes "$state")" -eq 0 ] \
    || fail "the first call's churn re-alarmed inside its own window"

  # Answer and release, then re-hold: a second, distinct captain call on the same
  # task id, with no status append, so the status signature cannot tell them apart.
  printf 'go ahead\n' > "$dir/decision.txt"
  run_hold "$dir" answer held-merge --decision-file "$dir/decision.txt" --release \
    || fail "could not record the captain's answer"
  run_hold "$dir" hold held-merge "${FM_TEST_CALL[@]}" --reason 'awaiting the captain a second time' \
    || fail "could not re-hold the task as a second captain call"

  hold_watch_surface "$dir" "$out" "$capture" 'idle, elapsed 3s' \
    || fail "the second captain call inherited the first call's silence"
  wakes=$(hold_stale_wakes "$state")
  [ "$wakes" -eq 1 ] \
    || fail "the second captain call produced $wakes first wakes instead of one"
  pass "a released-then-re-held task is a distinct captain call whose first sight still alarms"
}





# A captain hold is the other declared wait, but unlike paused: it has no
# current-state mapping, so a held mate reports `unknown` rather than `paused`.
# The bounded re-surface must still reach it, or a mate's hold rots invisibly:
# nothing else re-reads a quiet mate's endpoint.


test_secondmate_nonpaused_stale_remains_suppressed() {
  local dir state fakebin out capture_file statusf window key pane_hash sig pid
  dir=$(make_case secondmate-stale-suppressed); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/secondmate-working.status"
  window="test:fm-secondmate-working"
  printf 'idle while the parent supervises\n' > "$capture_file"
  printf 'window=%s\nkind=secondmate\n' "$window" > "$state/secondmate-working.meta"
  printf 'working: the parent supervises this secondmate\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-secondmate-working_status"
  key=$(printf '%s' "$window" | tr '.:/' '___')
  pane_hash=$(hash_text "idle while the parent supervises")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_pane_observation "$state" "$pid"; then
    reap "$pid"; fail "watcher surfaced an ordinary secondmate stale pane: $(cat "$out")"
  fi
  [ ! -s "$out" ] || { reap "$pid"; fail "ordinary secondmate stale pane printed a wake reason: $(cat "$out")"; }
  reap "$pid"
  pass "a non-paused secondmate retains normal stale suppression"
}

test_secondmate_unpause_clears_pause_tracking() {
  local dir state fakebin out statusf window key pid
  dir=$(make_case secondmate-unpause-clears); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; statusf="$state/secondmate-resumed.status"; window="test:fm-secondmate-resumed"
  printf 'window=%s\nkind=secondmate\n' "$window" > "$state/secondmate-resumed.meta"
  printf 'working: upstream landed\n' > "$statusf"
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-secondmate-resumed_status"
  key=${window//:/_}
  key=${key//\//_}
  key=${key//./_}
  : > "$state/.paused-$key"
  : > "$state/.paused-rechecked-$key"
  : > "$state/.paused-resurfaced-$key"
  : > "$state/.stale-$key"
  : > "$state/.stale-since-$key"
  : > "$state/.wedge-escalations-$key"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_pane_observation "$state" "$pid" || fail "watcher exited while reconciling a resumed secondmate: $(cat "$out")"
  [ ! -e "$state/.paused-$key" ] || { reap "$pid"; fail "resumed secondmate retained the pause marker"; }
  [ ! -e "$state/.stale-$key" ] || { reap "$pid"; fail "resumed secondmate retained stale tracking"; }
  [ ! -e "$state/.wedge-escalations-$key" ] || { reap "$pid"; fail "resumed secondmate retained wedge tracking"; }
  reap "$pid"
  pass "a resumed secondmate clears pause and stale tracking before stale exemption"
}

test_nonterminal_stale_pause_transitions_reclassify_unchanged_hash() {
  local dir state fakebin out capture_file window key pane_hash sig pid i
  dir=$(make_case nonterminal-stale-pause-transition); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-transition"
  printf 'idle awaiting external\n' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/transition.meta"
  printf 'paused: awaiting the upstream release\n' > "$state/transition.status"
  sig=$(seen_sig "$state/transition.status"); printf '%s' "$sig" > "$state/.seen-transition_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle awaiting external")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s\n' $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  export FM_FAKE_CREW_STATE='state: paused · source: status-log · awaiting the upstream release'

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=claude \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  i=0
  while [ "$i" -lt 600 ] && kill -0 "$pid" 2>/dev/null; do
    [ -e "$state/.paused-$key" ] && [ ! -e "$state/.stale-since-$key" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  kill -0 "$pid" 2>/dev/null || { reap "$pid"; fail "a stale hash that entered pause was wedge-escalated: $(cat "$out")"; }
  [ -e "$state/.paused-$key" ] || { reap "$pid"; fail "unchanged stale hash did not enter paused mode"; }
  [ ! -e "$state/.stale-since-$key" ] || { reap "$pid"; fail "pause transition retained its wedge timer"; }
  wait_pane_observation "$state" "$pid" || { reap "$pid"; fail "a stale hash that entered pause was wedge-escalated: $(cat "$out")"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional entered-pause watcher stop"

  printf 'working: upstream landed, resuming\n' > "$state/transition.status"
  sig=$(seen_sig "$state/transition.status"); printf '%s' "$sig" > "$state/.seen-transition_status"
  FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  i=0
  while [ "$i" -lt 600 ] && kill -0 "$pid" 2>/dev/null; do
    [ ! -e "$state/.paused-$key" ] && [ -s "$state/.stale-since-$key" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  kill -0 "$pid" 2>/dev/null || { reap "$pid"; fail "a stale hash that left pause did not resume wedge tracking: $(cat "$out")"; }
  [ ! -e "$state/.paused-$key" ] || { reap "$pid"; fail "unchanged stale hash retained paused mode after resume"; }
  [ -s "$state/.stale-since-$key" ] || { reap "$pid"; fail "unchanged stale hash did not restart wedge tracking after resume"; }
  wait_pane_observation "$state" "$pid" || { reap "$pid"; fail "a stale hash that left pause did not resume wedge tracking: $(cat "$out")"; }
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "unchanged stale hashes reclassify when a crew enters or leaves pause"
}

test_declared_pause_with_authoritative_work_stays_quiet() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case nonterminal-paused-recheck); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-pause-recheck"
  printf 'idle awaiting external\n' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/pause-recheck.meta"
  printf 'paused: awaiting the upstream release\n' > "$state/pause-recheck.status"
  sig=$(seen_sig "$state/pause-recheck.status"); printf '%s' "$sig" > "$state/.seen-pause-recheck_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle awaiting external")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  printf '1\n' > "$state/.count-$key"
  : > "$state/.paused-$key"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_pane_observation "$state" "$pid"; then
    reap "$pid"; fail "a declared pause under active work unexpectedly woke: $(cat "$out")"
  fi
  [ -e "$state/.paused-$key" ] || { reap "$pid"; fail "an active run erased the declared pause"; }
  [ ! -e "$state/.stale-since-$key" ] || { reap "$pid"; fail "a declared pause opened a wedge timer"; }
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "a classified declared pause stays quiet during authoritative active work"
}

test_paused_authoritative_working_retires_old_wedge_timer() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case paused-working-preserves-wedge-timer); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-paused-working"
  printf 'idle awaiting external\n' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/paused-working.meta"
  printf 'paused: awaiting the upstream release\n' > "$state/paused-working.status"
  sig=$(seen_sig "$state/paused-working.status"); printf '%s' "$sig" > "$state/.seen-paused-working_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle awaiting external")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  printf '1\n' > "$state/.count-$key"
  : > "$state/.paused-$key"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_pane_observation "$state" "$pid" || { reap "$pid"; fail "a declared pause woke under active work"; }
  [ ! -e "$state/.stale-since-$key" ] || { reap "$pid"; fail "a declared pause started wedge tracking"; }
  wait_pane_observation "$state" "$pid" || { reap "$pid"; fail "a repeated active-work pause woke"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional authoritative-working stop"

  # 65d5e7c2 excludes declared waits from live working-pane escalation.
  # An old timer from a prior working interval must therefore be retired.
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 \
    FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_pane_observation "$state" "$pid"; then
    reap "$pid"; fail "a still-declared wait wedge-escalated past the threshold under a working verdict: $(cat "$out")"
  fi
  [ ! -e "$state/.stale-since-$key" ] || { reap "$pid"; fail "a declared pause retained an old wedge timer"; }
  reap "$pid"
  grep -F "possible wedge" "$out" >/dev/null \
    && fail "a still-declared wait was reported as a possible wedge: $(cat "$out")"
  [ ! -e "$state/.wedge-escalations-$key" ] \
    || fail "a still-declared wait counted $(cat "$state/.wedge-escalations-$key") wedge escalation(s)"

  # Lifting the declaration restores the unchanged escalation, which is what
  # keeps the deferral above from being indistinguishable from no detection.
  printf 'working: resumed after the release landed\n' >> "$state/paused-working.status"
  sig=$(seen_sig "$state/paused-working.status"); printf '%s' "$sig" > "$state/.seen-paused-working_status"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_pane_observation "$state" "$pid" || { reap "$pid"; fail "lifting the pause did not start a fresh working interval"; }
  [ -s "$state/.stale-since-$key" ] || { reap "$pid"; fail "lifting the pause did not start wedge tracking"; }
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  wait_for_exit "$pid" 600 || fail "authoritative working state did not wedge-escalate past the threshold once the declaration was lifted"
  grep -F "possible wedge" "$out" >/dev/null || fail "authoritative working wedge escalation omitted its reason"
  [ ! -e "$state/.stale-since-$key" ] || fail "wedge timer remained after authoritative working escalation"
  unset FM_FAKE_CREW_STATE
  pass "active work keeps a declared pause outside the wedge timer, and lifting it restores escalation"
}

# --- consecutive wedge escalations on the same pane demand deep inspection ----
# Root cause of the PR #252 incident's ~20 minutes of unnoticed green: each
# wedge escalation fires, gets classified as "still validating" one poll later
# (the timer restarts, see wedge_timer_check), and repeats forever on a pane
# that never changes. A single escalation reason looks identical every round,
# so nothing in the payload itself signals "this has now happened N times in a
# row" - that judgment call was left entirely to the supervisor noticing the
# repetition on its own. This is the safety-net fix: past
# FM_WEDGE_DEMAND_INSPECT_COUNT consecutive escalations on the SAME pane, the
# wake reason itself carries a "demand-deep-inspection" marker.

test_wedge_escalation_marks_demand_deep_inspection_after_threshold() {
  local dir state fakebin out capture_file window key pane_hash sig pid n
  dir=$(make_case wedge-escalation); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-wedged"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/wedged.meta"
  printf 'working: still monitoring ci\n' > "$state/wedged.status"
  sig=$(seen_sig "$state/wedged.status"); printf '%s' "$sig" > "$state/.seen-wedged_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # The crew's pipeline is actively running: a static pane is normal (waiting on CI).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  # Priming round: first sighting of this stale hash classifies and absorbs it
  # (establishing .stale-$key and starting the wedge timer) without going
  # through wedge_timer_check at all - mirrors the existing wedge tests' Phase A.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_pane_observation "$state" "$pid"; then
    reap "$pid"; fail "watcher exited on the priming round (should absorb): $(cat "$out")"
  fi
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional wedge priming stop"

  mkdir -p "$state/wedged.inbox/handled"
  printf 'pending instruction\n' > "$state/wedged.inbox/001.msg"
  n=1
  while [ "$n" -le 3 ]; do
    # Backdate the wedge timer past the threshold before each round, mirroring
    # the existing wedge-escalation tests' Phase B (the subsequent-sight timer
    # path does not re-read the crew state).
    echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
    : > "$out"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_TASK_INBOX_GRACE_SECS=999999 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
    pid=$!
    wait_for_exit "$pid" 600 || fail "watcher did not escalate on consecutive wedge round $n: $(cat "$out")"
    grep -F "escalation $n" "$out" >/dev/null || fail "round $n did not report escalation count $n: $(cat "$out")"
    if [ "$n" -lt 3 ]; then
      grep -F "demand-deep-inspection" "$out" >/dev/null && fail "round $n escalated to demand-deep-inspection before the threshold: $(cat "$out")"
    else
      grep -F "demand-deep-inspection" "$out" >/dev/null || fail "round $n (threshold) did not demand deep inspection: $(cat "$out")"
    fi
    ack_stopped_cycle "$state" || fail "could not acknowledge wedge escalation round $n"
    n=$((n + 1))
  done
  [ "$(cat "$state/.wedge-escalations-$key" 2>/dev/null || echo 0)" = 3 ] || fail "escalation counter did not persist across consecutive rounds"
  unset FM_FAKE_CREW_STATE
  pass "consecutive wedge escalations on the same pane accumulate and demand deep inspection at the threshold"
}

test_wedge_escalation_resets_when_pane_becomes_active() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case wedge-escalation-reset); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-wedged-reset"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/wedged-reset.meta"
  printf 'working: still monitoring ci\n' > "$state/wedged-reset.status"
  sig=$(seen_sig "$state/wedged-reset.status"); printf '%s' "$sig" > "$state/.seen-wedged-reset_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # Pre-seed one escalation as if a prior wedge round already fired.
  printf '1\n' > "$state/.wedge-escalations-$key"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  # The pane content changes (the crew is active again): the hash no longer
  # matches, so the watcher resets escalation bookkeeping instead of escalating.
  printf 'new output, crew active again' > "$capture_file"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_pane_observation "$state" "$pid"; then
    reap "$pid"; fail "watcher exited on a fresh (changed) pane hash: $(cat "$out")"
  fi
  [ ! -e "$state/.wedge-escalations-$key" ] || fail "a changed pane hash did not reset the wedge-escalation counter"
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "a pane becoming active again resets the consecutive wedge-escalation counter"
}

# --- a stop request is honored mid-poll --------------------------------------
# Every stopper (the arm's signal path, the away-mode daemon, reap above) waits
# for the watcher to exit after one TERM, so TERM must end it through its EXIT
# cleanup at any point of a poll. A TERM trap body cannot promise that: bash
# defers it until the blocked command returns, and bash 5.2 can drop it outright
# when it is pending as a command substitution is parsed, which left CI watchers
# polling after reap until the job timed out. The pane capture here blocks on a
# FIFO whose writer never writes, so only a TERM honored mid-poll stops the
# watcher inside the bound; the released lock and acknowledgeable stop record
# prove its cleanup still ran.
test_term_stops_a_watcher_blocked_inside_a_poll() {
  local dir state fakebin out fifo window sig pid holder i rc
  dir=$(make_case term-blocked-poll); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; fifo="$dir/pane.fifo"; window="test:fm-blocked-capture"
  mkfifo "$fifo"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/blocked.meta"
  printf 'working: implementing\n' > "$state/blocked.status"
  sig=$(seen_sig "$state/blocked.status"); printf '%s' "$sig" > "$state/.seen-blocked_status"
  # Opening the write end waits for the capture to open the read end, and the
  # holder then keeps it open without writing, so that capture blocks mid-poll.
  ( exec 3> "$fifo"; : > "$dir/capture-blocked"; exec sleep 30 ) &
  holder=$!
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$fifo" \
    FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  i=0
  while [ ! -e "$dir/capture-blocked" ] && [ "$i" -lt 300 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  if [ ! -e "$dir/capture-blocked" ] || ! is_live_non_zombie "$pid"; then
    kill "$holder" 2>/dev/null || true; reap "$pid"
    fail "the watcher never blocked inside its pane capture: $(cat "$out")"
  fi
  kill "$pid" 2>/dev/null || true
  wait_for_exit "$pid" 600
  rc=$?
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  [ "$rc" -ne 124 ] || fail "TERM did not stop a watcher blocked inside a poll"
  [ ! -e "$state/.watch.lock" ] || fail "a watcher stopped mid-poll kept its singleton lock, so its cleanup did not run"
  ack_stopped_cycle "$state" || fail "could not acknowledge the stop of a watcher blocked inside a poll"
  pass "TERM stops a watcher blocked inside a poll and still runs its cleanup"
}

# --- held downtime-marker lock must not wedge a TERM'd watcher -------------
# fm-watch-triage-r1 flake (serial-1 CI): the EXIT cleanup publishes the
# downtime marker under .watcher-down.lock through an unbounded acquire, so a
# single TERM could strand the watcher inside its own trap for as long as a
# live foreign holder kept that lock - the observed watcher only died when a
# second TERM short-circuited the trap. The bounded cleanup acquire preserves
# the single-TERM stop; on timeout the publish is skipped and the singleton
# stays behind as ordinary dead-pid evidence for the next arm to clear.

# Start a watcher, hold its .watcher-down.lock from a live foreign subshell,
# and send exactly one TERM. Without <release-ticks> the lock stays held until
# the watcher exits. With it, the watcher runs as a handling successor, whose
# poll loop never takes the marker lock, and the holder arms FIFOs as its pid
# record before the TERM. Only the TERM'd watcher's cleanup reads them, and a
# second read comes only from a retry after a completed failed acquire, so that
# read marks real contention in $dir/marker-lock-contended; the holder then
# frees the lock <release-ticks> tenths of a second later. The caller's environment
# reaches the watcher; its wait_for_exit code lands in HELD_MARKER_LOCK_RC.
term_watcher_with_held_marker_lock() {  # <dir> [release-ticks]
  local dir=$1 release_ticks=${2:-} successor=0 state fakebin out capture_file window sig pid holder i
  state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-held-marker-lock"
  printf 'Working...' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/heldlock.meta"
  printf 'working: implementing\n' > "$state/heldlock.status"
  sig=$(seen_sig "$state/heldlock.status"); printf '%s' "$sig" > "$state/.seen-heldlock_status"
  [ -z "$release_ticks" ] || successor=1
  FM_WATCH_HANDLING_SUCCESSOR=$successor \
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "the marker-lock watcher never completed a poll: $(cat "$out")"
  fi
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1" || exit 1
    lock=$2 held=$3 release=$4 contended=$5 release_ticks=$6
    fm_lock_acquire_wait_max "$lock" 5 || exit 1
    if [ -n "$release_ticks" ]; then
      record="$(fm_lock_link_owner "$lock")/pid"
      mkfifo "$record.fifo" "$record.retry" && mv -f "$record.fifo" "$record" || exit 1
      (
        exec 3> "$record"
        mv -f "$record.retry" "$record"
        printf "%s\n" "$$" >&3
        exec 3>&-
        exec 3> "$record"
        printf "%s\n" "$$" > "$record.next" && mv -f "$record.next" "$record"
        printf "%s\n" "$$" >&3
        exec 3>&-
        : > "$contended"
      ) &
      writer=$!
      : > "$held"
      i=0
      while [ ! -e "$contended" ] && [ ! -e "$release" ] && [ "$i" -lt 600 ]; do
        sleep 0.1
        i=$((i + 1))
      done
      if [ -e "$contended" ]; then
        wait "$writer"
      else
        while kill -0 "$writer" 2>/dev/null; do
          cat "$record" > /dev/null
        done
        wait "$writer"
        rm -f "$contended"
      fi
      i=0
      while [ "$i" -lt "$release_ticks" ]; do
        sleep 0.1
        i=$((i + 1))
      done
    else
      : > "$held"
      i=0
      while [ ! -e "$release" ] && [ "$i" -lt 600 ]; do
        sleep 0.1
        i=$((i + 1))
      done
    fi
    fm_lock_release "$lock"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state/.watcher-down.lock" "$dir/marker-lock-held" \
    "$dir/release-marker-lock" "$dir/marker-lock-contended" \
    "$release_ticks" &
  holder=$!
  i=0
  while [ ! -e "$dir/marker-lock-held" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  if [ ! -e "$dir/marker-lock-held" ]; then
    kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true
    reap "$pid"; fail "the fixture could not take the downtime-marker lock"
  fi
  kill "$pid" 2>/dev/null || true
  wait_for_exit "$pid" 600
  HELD_MARKER_LOCK_RC=$?
  : > "$dir/release-marker-lock"
  wait "$holder" 2>/dev/null || true
  HELD_MARKER_LOCK_PID=$pid
}

test_term_stops_a_watcher_whose_cleanup_marker_lock_is_held() {
  local dir state
  dir=$(make_case term-held-marker-lock); state="$dir/state"
  # A live foreign holder keeps .watcher-down.lock across the TERM, so the
  # watcher's EXIT cleanup can only finish by out-waiting its bounded acquire
  # rather than spinning on the marker lock forever.
  term_watcher_with_held_marker_lock "$dir"
  [ "$HELD_MARKER_LOCK_RC" -ne 124 ] \
    || fail "TERM did not stop a watcher whose downtime-marker lock was held"
  [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" = "$HELD_MARKER_LOCK_PID" ] \
    || fail "a watcher whose marker publish timed out lost its stale singleton evidence"
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1" && fm_recovery_transition "$2" clear-stale-lock "$3" downtime
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state/.watcher-down" "$state/.watch.lock" \
    || fail "the retained singleton did not clear once the marker lock freed"
  [ ! -e "$state/.watch.lock" ] \
    || fail "the stale singleton survived its clear-stale-lock"
  ack_stopped_cycle "$state" \
    || fail "could not acknowledge the stop after the marker lock freed"
  pass "TERM stops a watcher whose downtime-marker lock is held, retaining stale evidence"
}

# The cleanup bound is decimal seconds: a zero spelled with leading zeros falls
# back to the 2s default instead of giving up at its first contended attempt,
# so it retries after that failed attempt, and a leading-zero value such as 08
# is an 8s bound rather than an invalid octal literal or the 2s default, so it
# still outwaits a marker lock freed 3s after the cleanup's contended retry.
test_cleanup_marker_lock_bound_is_decimal_with_zero_default() {
  local bound ticks dir state
  for bound in 00:0 08:30; do
    ticks=${bound#*:}; bound=${bound%%:*}
    dir=$(make_case "term-marker-lock-bound-$bound"); state="$dir/state"
    FM_WATCHER_CLEANUP_LOCK_BOUND=$bound term_watcher_with_held_marker_lock "$dir" "$ticks"
    [ "$HELD_MARKER_LOCK_RC" -ne 124 ] \
      || fail "TERM did not stop a watcher with cleanup lock bound $bound"
    [ -e "$dir/marker-lock-contended" ] \
      || fail "cleanup lock bound $bound never contended on the held marker lock"
    [ ! -e "$state/.watch.lock" ] \
      || fail "cleanup lock bound $bound gave up before the marker lock freed"
    ack_stopped_cycle "$state" \
      || fail "could not acknowledge the stop under cleanup lock bound $bound"
  done
  pass "the cleanup marker-lock bound is decimal and zero falls back to the default"
}

# --- busy pane duration bound: a completed-turn age gate on top of busy -----
# 2026-07 hibit-agent-focus-nonsteal-r1 incident: a busy pane (herdr "working"
# and/or the harness's rendered busy footer) is unconditional, unbounded proof
# of liveness in every existing classifier, so a genuinely hung foreground tool
# call behind a busy signature ran undetected for 25h. BUSY_TURN_MAX_SECS bounds
# how long a busy pane may run with no completed turn (state/<id>.turn-ended, or
# the task's spawn record before any turn completes); past the bound, panes
# without a declared external wait or verified captain-held transfer take the
# SAME wedge_timer_check already used for a provably-working non-busy stale.
# Escalation reuses the identical stale reason, escalation counter, and
# demand-deep-inspection marker - never an
# automatic interrupt or restart.

make_busy_observation_case() {
  local dir
  dir=$(make_case "$1") || return 1
  mkdir -p "$dir/config" "$dir/data"
  # These cases drive pane observation, without running periodic checks.
  : > "$dir/state/.last-check"
  printf '%s\n' "$dir"
}

test_busy_pane_below_turn_age_bound_is_absorbed() {
  local dir state fakebin out capture_file window key sig pid
  dir=$(make_busy_observation_case busy-below-turn-age); state="$dir/state"; fakebin="$dir/fakebin"
  local FM_HOME="$dir" FM_CONFIG_OVERRIDE="$dir/config" FM_DATA_OVERRIDE="$dir/data"
  export FM_HOME FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-busy-fresh"
  printf 'Working... (12.3s)' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=claude\n' "$window" > "$state/busy-fresh.meta"
  record_claude_busy "$state" busy-fresh
  printf 'working: setup complete\n' > "$state/busy-fresh.status"
  sig=$(seen_sig "$state/busy-fresh.status"); printf '%s' "$sig" > "$state/.seen-busy-fresh_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  touch "$state/busy-fresh.turn-ended"
  prime_turnend_seen "$state/busy-fresh.turn-ended"

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=999 FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_pane_observation "$state" "$pid"; then
    reap "$pid"; fail "a busy pane below the turn-age bound was escalated: $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "a busy pane below the turn-age bound printed a wake reason"
  [ ! -e "$state/.stale-since-$key" ] || fail "a busy pane below the turn-age bound started a wedge timer"
  reap "$pid"
  pass "a busy worker below the turn-age bound remains working with no escalation"
}

test_busy_pane_stable_hash_escalates_past_turn_age_bound() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_busy_observation_case busy-stable-hash-turn-age); state="$dir/state"; fakebin="$dir/fakebin"
  local FM_HOME="$dir" FM_CONFIG_OVERRIDE="$dir/config" FM_DATA_OVERRIDE="$dir/data"
  export FM_HOME FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-busy-stable"
  printf 'Working...' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=claude\n' "$window" > "$state/busy-stable.meta"
  record_claude_busy "$state" busy-stable
  printf 'working: setup complete\n' > "$state/busy-stable.status"
  sig=$(seen_sig "$state/busy-stable.status"); printf '%s' "$sig" > "$state/.seen-busy-stable_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "Working...")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # No completed turn ever recorded for this task: age the spawn record itself.
  touch -t 200001010000 "$state/busy-stable.meta"

  # Phase A: past the bound, the stable-hash busy pane is absorbed but starts
  # the wedge timer (mirrors the existing provably-working-stale Phase A/B).
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_pane_observation "$state" "$pid"; then
    reap "$pid"
    fail "stable-hash busy fixture exited before the wedge threshold: output=$(cat "$out"); queue=$(cat "$state/.wake-queue" 2>/dev/null); recovery=$(cat "$state/.watcher-down" 2>/dev/null); triage=$(tail -n 8 "$state/.watch-triage.log" 2>/dev/null)"
  fi
  [ -s "$state/.stale-since-$key" ] || fail "a stable-hash busy pane past the turn-age bound did not start a wedge timer"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional stable-hash phase-A stop"

  # Phase B: backdate the wedge timer past the threshold; the next poll escalates.
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  mkdir -p "$state/busy-stable.inbox/handled"
  printf 'pending instruction\n' > "$state/busy-stable.inbox/001.msg"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_TASK_INBOX_GRACE_SECS=999999 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 600 || fail "a stable-hash busy pane did not wedge-escalate past the turn-age bound: output=$(cat "$out") queue=$(cat "$state/.wake-queue" 2>/dev/null) triage=$(cat "$state/.watch-triage.log" 2>/dev/null)"
  grep -F "stale: $window" "$out" >/dev/null || fail "busy turn-age escalation did not print the stale wake"
  grep -F "possible wedge" "$out" >/dev/null || fail "busy turn-age escalation did not flag a possible wedge"
  pass "a busy worker with a stable pane hash still escalates once its completed-turn age reaches the bound"
}

# Regression fixture for the incident's actual masking condition: Pi's rendered
# elapsed-time footer changes every poll, so the pane hash never repeats and the
# watcher always takes the "new hash" branch, never the stable-hash one above.
test_busy_pane_changing_hash_escalates_past_turn_age_bound() {
  local dir state fakebin out capture_file window key pid
  dir=$(make_busy_observation_case busy-changing-hash-turn-age); state="$dir/state"; fakebin="$dir/fakebin"
  local FM_HOME="$dir" FM_CONFIG_OVERRIDE="$dir/config" FM_DATA_OVERRIDE="$dir/data"
  export FM_HOME FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-busy-ticking"
  printf 'Working... (3600.1s)' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=claude\n' "$window" > "$state/busy-ticking.meta"
  record_claude_busy "$state" busy-ticking
  printf 'working: setup complete\n' > "$state/busy-ticking.status"
  sig=$(seen_sig "$state/busy-ticking.status"); printf '%s' "$sig" > "$state/.seen-busy-ticking_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  touch -t 200001010000 "$state/busy-ticking.meta"
  # No pre-seeded .hash-<key>: with a real ticking elapsed footer, every poll
  # lands here (h != prev) - the reproduction's actual masking condition.

  # Phase A: first sight past the bound absorbs and starts the wedge timer,
  # without ever needing the "genuinely stale" hash-match path.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_pane_observation "$state" "$pid"; then
    reap "$pid"; fail "a changing-hash busy pane past the turn-age bound escalated before the wedge threshold: $(cat "$out")"
  fi
  [ -s "$state/.stale-since-$key" ] || fail "a changing-hash busy pane past the turn-age bound did not start a wedge timer"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional changing-hash phase-A stop"

  # Phase B: another tick (still a fresh, never-before-seen hash) plus a
  # backdated wedge timer escalates exactly as the stable-hash case does.
  printf 'Working... (3601.2s)' > "$capture_file"
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  mkdir -p "$state/busy-ticking.inbox/handled"
  printf 'pending instruction\n' > "$state/busy-ticking.inbox/001.msg"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_TASK_INBOX_GRACE_SECS=999999 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 600 || fail "a changing-hash busy pane did not wedge-escalate past the turn-age bound"
  grep -F "stale: $window" "$out" >/dev/null || fail "busy turn-age escalation (changing hash) did not print the stale wake"
  grep -F "possible wedge" "$out" >/dev/null || fail "busy turn-age escalation (changing hash) did not flag a possible wedge"
  pass "a busy worker whose pane hash changes every poll still escalates once its completed-turn age reaches the bound"
}

test_busy_pane_turn_end_touch_resets_age() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_busy_observation_case busy-turn-end-resets-age); state="$dir/state"; fakebin="$dir/fakebin"
  local FM_HOME="$dir" FM_CONFIG_OVERRIDE="$dir/config" FM_DATA_OVERRIDE="$dir/data"
  export FM_HOME FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-busy-reset"
  printf 'Working...' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=claude\n' "$window" > "$state/busy-reset.meta"
  record_claude_busy "$state" busy-reset
  printf 'working: setup complete\n' > "$state/busy-reset.status"
  sig=$(seen_sig "$state/busy-reset.status"); printf '%s' "$sig" > "$state/.seen-busy-reset_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "Working...")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # A wedge is already mid-escalation, as if several over-age polls already ran.
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  printf '1\n' > "$state/.wedge-escalations-$key"
  # The worker's most recent turn just completed: touching turn-ended resets age.
  touch "$state/busy-reset.turn-ended"
  prime_turnend_seen "$state/busy-reset.turn-ended"

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=3600 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_pane_observation "$state" "$pid"; then
    reap "$pid"; fail "a freshly completed turn on a busy pane was still escalated: $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "a freshly completed turn on a busy pane printed a wake reason"
  [ ! -e "$state/.stale-since-$key" ] || fail "a freshly completed turn did not clear the wedge timer"
  [ ! -e "$state/.wedge-escalations-$key" ] || fail "a freshly completed turn did not clear the escalation counter"
  reap "$pid"
  pass "touching a busy worker's completed-turn marker resets the age and prevents an old-age escalation"
}

test_busy_pane_native_progress_resets_age() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_busy_observation_case busy-native-progress-resets-age); state="$dir/state"; fakebin="$dir/fakebin"
  local FM_HOME="$dir" FM_CONFIG_OVERRIDE="$dir/config" FM_DATA_OVERRIDE="$dir/data"
  export FM_HOME FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-busy-reset"
  printf 'Working...' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=claude\n' "$window" > "$state/busy-reset.meta"
  record_claude_busy "$state" busy-reset
  printf 'working: setup complete\n' > "$state/busy-reset.status"
  sig=$(seen_sig "$state/busy-reset.status"); printf '%s' "$sig" > "$state/.seen-busy-reset_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "Working...")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # A wedge is already mid-escalation, as if several over-age polls already ran.
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  printf '1\n' > "$state/.wedge-escalations-$key"
  # The worker has progressed without completing its long native turn.
  touch "$state/busy-reset.progress"
  touch -t 200001010000 "$state/busy-reset.meta"
  touch -t 200001010000 "$state/busy-reset.turn-ended"
  prime_turnend_seen "$state/busy-reset.turn-ended"

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=3600 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_pane_observation "$state" "$pid"; then
    reap "$pid"; fail "a fresh native activity on a busy pane was still escalated: $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "a fresh native activity on a busy pane printed a wake reason"
  [ ! -e "$state/.stale-since-$key" ] || fail "a fresh native activity did not clear the wedge timer"
  [ ! -e "$state/.wedge-escalations-$key" ] || fail "a fresh native activity did not clear the escalation counter"
  reap "$pid"
  pass "native progress resets busy age without a completed turn or notification"
}

test_busy_pane_live_transcript_resets_age() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case busy-transcript-resets-age); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-busy-reset"
  printf 'Working...' > "$capture_file"
  printf '{"type":"session_meta"}\n' > "$dir/chat.jsonl"
  printf '{"session": "%s", "status": "archived"}\n{"session": "%s", "status": "active"}\n' "$dir/old.jsonl" "$dir/chat.jsonl" > "$dir/sessions.jsonl"
  printf 'window=%s\nkind=ship\nharness=claude\nsessions_file=%s\n' "$window" "$dir/sessions.jsonl" > "$state/busy-reset.meta"
  record_claude_busy "$state" busy-reset
  printf 'working: setup complete\n' > "$state/busy-reset.status"
  sig=$(seen_sig "$state/busy-reset.status"); printf '%s' "$sig" > "$state/.seen-busy-reset_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "Working...")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # A wedge is already mid-escalation, as if several over-age polls already ran.
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  printf '1\n' > "$state/.wedge-escalations-$key"
  # The model keeps writing its live transcript inside one long turn.
  touch -t 200001010000 "$state/busy-reset.meta"
  touch -t 200001010000 "$state/busy-reset.turn-ended"
  prime_turnend_seen "$state/busy-reset.turn-ended"

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=3600 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_pane_observation "$state" "$pid"; then
    reap "$pid"; fail "a live transcript on a busy pane was still escalated: $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "a live transcript on a busy pane printed a wake reason"
  [ ! -e "$state/.stale-since-$key" ] || fail "a live transcript did not clear the wedge timer"
  [ ! -e "$state/.wedge-escalations-$key" ] || fail "a live transcript did not clear the escalation counter"
  reap "$pid"
  pass "a live session transcript resets busy age without a completed turn"
}

test_busy_pane_repeated_escalation_reaches_demand_deep_inspection() {
  local dir state fakebin out capture_file window key pane_hash sig pid n
  dir=$(make_busy_observation_case busy-turn-age-demand-inspect); state="$dir/state"; fakebin="$dir/fakebin"
  local FM_HOME="$dir" FM_CONFIG_OVERRIDE="$dir/config" FM_DATA_OVERRIDE="$dir/data"
  export FM_HOME FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-busy-demand-inspect"
  printf 'Working...' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=claude\n' "$window" > "$state/busy-demand.meta"
  record_claude_busy "$state" busy-demand
  printf 'working: setup complete\n' > "$state/busy-demand.status"
  sig=$(seen_sig "$state/busy-demand.status"); printf '%s' "$sig" > "$state/.seen-busy-demand_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "Working...")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  touch -t 200001010000 "$state/busy-demand.turn-ended"
  prime_turnend_seen "$state/busy-demand.turn-ended"

  # Priming round: first sighting past the turn-age bound absorbs and starts
  # the wedge timer, mirroring the existing provably-working wedge tests.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_pane_observation "$state" "$pid"; then
    reap "$pid"; fail "priming round for busy turn-age escalation was not absorbed: $(cat "$out")"
  fi
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional busy-wedge priming stop"

  mkdir -p "$state/busy-demand.inbox/handled"
  printf 'pending instruction\n' > "$state/busy-demand.inbox/001.msg"
  n=1
  while [ "$n" -le 3 ]; do
    echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
    : > "$out"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_TASK_INBOX_GRACE_SECS=999999 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
    pid=$!
    wait_for_exit "$pid" 600 || fail "busy turn-age escalation round $n did not escalate: $(cat "$out")"
    grep -F "escalation $n" "$out" >/dev/null || fail "busy turn-age round $n did not report escalation count $n: $(cat "$out")"
    if [ "$n" -lt 3 ]; then
      grep -F "demand-deep-inspection" "$out" >/dev/null && fail "busy turn-age round $n escalated to demand-deep-inspection before the threshold: $(cat "$out")"
    else
      grep -F "demand-deep-inspection" "$out" >/dev/null || fail "busy turn-age round $n (threshold) did not demand deep inspection: $(cat "$out")"
    fi
    ack_stopped_cycle "$state" || fail "could not acknowledge busy turn-age escalation round $n"
    n=$((n + 1))
  done
  [ "$(cat "$state/.wedge-escalations-$key" 2>/dev/null || echo 0)" = 3 ] || fail "busy turn-age escalation counter did not persist across consecutive rounds"
  pass "repeated busy turn-age escalations reuse the existing escalation counter and demand deep inspection at the threshold"
}

# --- declared pause + busy pane: the busy-turn bound must honor the declaration
# A single foreground call can keep a declared external wait semantically busy
# past the completed-turn bound, bypassing the ordinary stale-pause path.
# This fixture pins all three halves of the contract: the declared pause is
# absorbed instead of wedged (A), it is still rechecked on the long
# PAUSE_RESURFACE_SECS cadence so a forgotten wait cannot rot invisibly (B), and
# lifting the declaration on the SAME busy over-age pane restores the wedge
# escalation, proving the discriminator is the worker's own declaration and not a
# blanket silencing of the escalator (C).
test_busy_declared_pause_is_rechecked_not_wedge_escalated() {
  local dir state fakebin out capture_file window key sig pid statusf back
  dir=$(make_busy_observation_case busy-declared-pause); state="$dir/state"; fakebin="$dir/fakebin"
  local FM_HOME="$dir" FM_CONFIG_OVERRIDE="$dir/config" FM_DATA_OVERRIDE="$dir/data"
  export FM_HOME FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-review-scout"
  statusf="$state/review-scout.status"
  printf 'Working... (7200.4s) lavish-axi poll' > "$capture_file"
  printf 'window=%s\nkind=scout\nharness=claude\n' "$window" > "$state/review-scout.meta"
  record_claude_busy "$state" review-scout
  printf 'paused: hosting the Lavish review, awaiting captain feedback\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-review-scout_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  # No completed turn for hours (the single blocking poll call): age the spawn
  # record itself, exactly as the never-completed-a-turn fixtures above do.
  touch -t 200001010000 "$state/review-scout.meta"
  # No pre-seeded .hash-<key>: a live harness footer ticks, so every poll lands
  # on the changed-hash branch - the review scout's real masking condition.

  # Phase A: past the bound, with the wedge threshold set as low as it goes, the
  # declared pause is absorbed on the long cadence and never starts a wedge.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_FAKE_CREW_STATE='state: working · source: pane · harness busy (claude-hook)' \
    FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=1 FM_PAUSE_RESURFACE_SECS=999 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_pane_observation "$state" "$pid" || { reap "$pid"; fail "a declared pause on a busy review pane was escalated: $(cat "$out")"; }
  reap "$pid"
  [ ! -s "$out" ] || fail "a declared pause on a busy review pane printed a wake reason: $(cat "$out")"
  [ -e "$state/.paused-$key" ] || fail "the busy-turn bound did not apply the declared-pause cadence"
  [ ! -e "$state/.stale-since-$key" ] || fail "a declared pause on a busy pane started the wedge timer"
  [ ! -e "$state/.wedge-escalations-$key" ] || fail "a declared pause on a busy pane incremented the escalation counter"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional declared-pause phase-A stop"

  # Phase B: age the pause past the (now normal) long cadence and let the pane
  # settle on one stable hash, so the still-busy pane takes the repeat-hash
  # branch whose pause bookkeeping the bound must not wipe. It re-surfaces once
  # as a recheck, never as a wedge.
  back=$(( $(date +%s) - 500 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-review-scout_status"
  printf '%s' "$(hash_text "$(cat "$capture_file")")" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_FAKE_CREW_STATE='state: working · source: pane · harness busy (claude-hook)' \
    FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=1 FM_PAUSE_RESURFACE_SECS=240 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_pane_observation "$state" "$pid" || { reap "$pid"; fail "a declared pause woke after its cadence"; }
  reap "$pid"
  grep -F 'declared wait:' "$state/.watch-triage.log" >/dev/null || fail "the periodic wait was not recorded"
  grep -F "possible wedge" "$out" >/dev/null && fail "a declared pause on a busy pane was mislabeled a possible wedge: $(cat "$out")"
  [ -e "$state/.paused-resurfaced-$key" ] || fail "the declared-pause re-surface throttle was cleared by the busy-turn bound"
  [ ! -e "$state/.stale-since-$key" ] || fail "a declared-pause recheck used the wedge timer"
  ack_stopped_cycle "$state" || fail "could not acknowledge the declared-pause recheck"

  # Phase C: the pause is lifted on the SAME busy, over-age pane. Nothing else
  # changes, so a still-absorbed pane here would mean the bound was silenced
  # rather than taught the declaration. It must wedge-escalate exactly as before.
  printf 'working: review closed, resuming the sweep\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-review-scout_status"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_FAKE_CREW_STATE='state: working · source: pane · harness busy (claude-hook)' \
    FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=999 FM_PAUSE_RESURFACE_SECS=999 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_pane_observation "$state" "$pid" || { reap "$pid"; fail "a lifted pause escalated before the wedge threshold: $(cat "$out")"; }
  reap "$pid"
  [ -s "$state/.stale-since-$key" ] || fail "a lifted pause did not restore the busy-turn wedge timer"
  [ ! -e "$state/.paused-$key" ] || fail "a lifted pause left stale declared-pause bookkeeping behind"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional lifted-pause priming stop"

  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  mkdir -p "$state/review-scout.inbox/handled"
  printf 'pending instruction\n' > "$state/review-scout.inbox/001.msg"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_FAKE_CREW_STATE='state: working · source: pane · harness busy (claude-hook)' \
    FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=240 FM_PAUSE_RESURFACE_SECS=999 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_TASK_INBOX_GRACE_SECS=999999 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 600 || { reap "$pid"; fail "a lifted pause on an over-age busy pane no longer wedge-escalates"; }
  grep -F "possible wedge" "$out" >/dev/null || fail "the restored busy-turn escalation did not flag a possible wedge: $(cat "$out")"
  pass "a busy pane under a declared pause is rechecked on the long cadence, and lifting the pause restores the wedge escalation"
}

# --- declared pause + busy pane + AWAY MODE: the bound must hand off, not decorate
# Away mode is daemon-owned: the watcher reverts to one-shot and lets the daemon
# classify. The busy-turn bound used to be the one stale path that ignored that,
# running the wedge timer under afk and handing the daemon a wake already decorated
# as a possible wedge. That decoration outranks the daemon's own pause verdict, so a
# crew that declared the wait itself was wedge-escalated once per
# FM_STALE_ESCALATE_SECS for as long as the wait lasted, with the escalation count
# climbing into demand-deep-inspection on a pane nobody needed to inspect.
# Phase A pins the handoff: the plain window identity, no wedge timer, no escalation
# counter, and no normal-mode pause bookkeeping (the daemon owns that in away mode).
# Phase B re-arms on the same unchanged pane and pins the one-shot: a second wake
# here is what the climbing ladder looked like. Phase C drives the discriminator
# apart on the SAME afk, busy, over-age pane - lifting the declaration restores the
# wedge escalation, so this is the worker's declaration being honored rather than
# away mode silencing the escalator.


# --- declared pause + busy pane + AWAY MODE + a TICKING footer: one wake per declaration
# The static-pane case above cannot tell a hash-keyed one-shot from a
# declaration-keyed one, because its capture never changes between polls. The
# incident pane's harness footer ticks on every capture, so a one-shot keyed on the
# pane hash re-fires on every poll, and the daemon, which relaunches the watcher
# after each handled wake, is woken in a loop for the whole declared wait. This
# fixture's fake tmux renders a fresh footer on EVERY capture-pane and asserts that
# divergence outright on every re-arm (.hash-<key> moves, .count-<key> never
# climbs), so the one-wake assertion across five silent re-arms cannot pass
# vacuously on a pane that happened to sit still. Round 1 also starts from an
# undeclared wedge timer and escalation count, which the handoff must clear the
# way the normal-mode absorber does, so lifting the declaration later starts the
# wedge path from a fresh timer rather than resuming a stale count.


# Behavioral proof that the production default (no FM_BUSY_TURN_MAX_SECS override
# anywhere in this env) is 3600s: a completed turn 5 minutes old must not start a
# wedge timer, while one 66 minutes old must - bracketing the default around 3600
# without waiting a literal hour.
test_busy_pane_default_turn_age_bound_is_3600s() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_busy_observation_case busy-default-turn-age); state="$dir/state"; fakebin="$dir/fakebin"
  local FM_HOME="$dir" FM_CONFIG_OVERRIDE="$dir/config" FM_DATA_OVERRIDE="$dir/data"
  export FM_HOME FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-busy-default"
  printf 'Working...' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=claude\n' "$window" > "$state/busy-default.meta"
  record_claude_busy "$state" busy-default
  printf 'working: setup complete\n' > "$state/busy-default.status"
  sig=$(seen_sig "$state/busy-default.status"); printf '%s' "$sig" > "$state/.seen-busy-default_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "Working...")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"

  set_mtime $(( $(date +%s) - 300 )) "$state/busy-default.turn-ended"
  prime_turnend_seen "$state/busy-default.turn-ended"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_pane_observation "$state" "$pid"; then
    reap "$pid"; fail "a 5-minute-old completed turn tripped the default busy-turn-age bound: $(cat "$out")"
  fi
  [ ! -e "$state/.stale-since-$key" ] || fail "a 5-minute-old completed turn started a wedge timer under the default bound"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional five-minute-bound stop"

  set_mtime $(( $(date +%s) - 4000 )) "$state/busy-default.turn-ended"
  prime_turnend_seen "$state/busy-default.turn-ended"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_pane_observation "$state" "$pid"; then
    reap "$pid"; fail "a 66-minute-old completed turn escalated before the wedge threshold under the default bound: $(cat "$out")"
  fi
  [ -s "$state/.stale-since-$key" ] || fail "a 66-minute-old completed turn did not start a wedge timer under the default bound (default is not 3600s)"
  reap "$pid"
  pass "the production default busy-turn-age bound is 3600s (5min under does not wedge, 66min over does)"
}

test_nonterminal_stale_repairs_missing_or_corrupt_timer() {
  local dir state fakebin out capture_file window key pane_hash sig pid since
  dir=$(make_case nonterminal-stale-timer-repair); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-quiet-timer"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/quiet-timer.meta"
  printf 'working: still compiling\n' > "$state/quiet-timer.status"
  sig=$(seen_sig "$state/quiet-timer.status"); printf '%s' "$sig" > "$state/.seen-quiet-timer_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_numeric_file "$state/.stale-since-$key" 300 || { reap "$pid"; fail "matching stale suppressor with missing timer did not initialize stale-since"; }
  if ! kill -0 "$pid" 2>/dev/null; then
    wait "$pid" 2>/dev/null || true
    fail "watcher exited while repairing a missing stale-since timer: $(cat "$out")"
  fi
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "missing stale-since repair enqueued a wake"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional missing-timer repair stop"

  printf 'corrupt\n' > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_numeric_file "$state/.stale-since-$key" 300 || { reap "$pid"; fail "matching stale suppressor with corrupt timer did not repair stale-since"; }
  since=$(cat "$state/.stale-since-$key" 2>/dev/null || true)
  [ "$since" != "corrupt" ] || { reap "$pid"; fail "corrupt stale-since value was left in place"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "corrupt stale-since repair enqueued a wake"; }
  reap "$pid"
  pass "matching non-terminal stale suppressors repair missing or corrupt stale-since timers"
}

# --- quiet pane, worktree still being written: deferred, never wedge-escalated -
# The live 2026-08-14 case: one crew produced eight consecutive possible-wedge
# escalations in an afternoon, three of them demanding deep inspection, while it
# was demonstrably writing source, then tests, then documentation. The detector's
# two inputs (pane quietness, run step) cannot see that, so the pane looks frozen.
# Both halves of the contract are asserted on the SAME fixture, because the whole
# point is that only the worktree evidence differs: writing defers, silent
# escalates on the unchanged schedule.
# Every wait below is the file's standard one (wait_poll_cycle for an absorbing
# watcher, a 100-tick wait_for_exit for an escalating one), because the poll these
# tests assert on is the ONE poll that spawns the bounded worktree walk: on a
# loaded runner it outlives a fixed liveness budget, and a round reaped before it
# finished reports a lost deferral instead of the deferral under test.
test_wedge_escalation_deferred_while_worktree_is_written() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid wt back i
  dir=$(make_case wedge-worktree-writes); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-writing"; wt="$dir/wt"
  mkdir -p "$wt/src"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\nworktree=%s\n' "$window" "$wt" > "$state/writing.meta"
  printf 'working: implementing\n' > "$state/writing.status"
  sig=$(seen_sig "$state/writing.status"); printf '%s' "$sig" > "$state/.seen-writing_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # Already-classified hash with an idle window that opened 500s ago, so the very
  # first stale poll lands straight on the at-threshold wedge branch (this repeat
  # path never re-reads crew state, so the worktree evidence is the only input
  # that can change the outcome).
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  back=$(( $(date +%s) - 500 ))
  echo "$back" > "$state/.stale-since-$key"
  set_mtime "$back" "$state/.stale-since-$key"

  # Phase A: the crew wrote a file after the idle window opened. Deferred.
  printf 'int main(void) { return 0; }\n' > "$wt/src/main.c"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 \
    FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  for ((i=0; i<600; i++)); do
    if [ -e "$state/.writing-since-$key" ] &&
      [ "$(cat "$state/.stale-since-$key" 2>/dev/null || echo 0)" -gt "$back" ]; then break; fi
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  [ ! -s "$out" ] || { reap "$pid"; fail "a written-worktree deferral printed a wake reason: $(cat "$out")"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "a written-worktree deferral enqueued a wake"; }
  [ -e "$state/.writing-since-$key" ] || { reap "$pid"; fail "the write-deferral chain marker was not recorded"; }
  [ ! -e "$state/.wedge-escalations-$key" ] || { reap "$pid"; fail "a deferral advanced the wedge escalation counter"; }
  [ "$(cat "$state/.stale-since-$key" 2>/dev/null || echo 0)" -gt "$back" ] \
    || { reap "$pid"; fail "a deferral did not restart the idle timer, so the next window cannot re-probe"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional phase-A watcher stop"

  # Phase B: same fixture, same quiet pane, but nothing written during this idle
  # window (the crew really is stalled). The unchanged schedule must still fire.
  set_mtime "$(( $(date +%s) - 900 ))" "$wt/src/main.c"
  echo "$back" > "$state/.stale-since-$key"
  set_mtime "$back" "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 \
    FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 600 || fail "a stalled crew that wrote nothing did not wedge-escalate on the existing schedule"
  grep -F "stale: $window" "$out" >/dev/null || fail "the stalled-crew escalation did not print a stale wake"
  grep -F "possible wedge" "$out" >/dev/null || fail "the stalled-crew escalation did not flag a possible wedge"
  [ "$(cat "$state/.wedge-escalations-$key" 2>/dev/null || true)" = 1 ] || fail "the stalled-crew escalation was not counted"
  [ ! -e "$state/.stale-since-$key" ] || fail "the idle timer was not cleared after a real escalation"
  [ ! -e "$state/.writing-since-$key" ] || fail "the write-deferral chain outlived a real escalation"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the stalled-crew escalation failed"
  awk -F '\t' -v key="$window" '$3 == "check" && $4 == key && $5 ~ /possible wedge, escalation/ { found=1 } END { exit !found }' "$drain_out" \
    || fail "the stalled-crew escalation was not queued: $(cat "$drain_out")"
  pass "a quiet pane writing its own worktree is deferred, while one writing nothing still wedge-escalates on the unchanged schedule"
}

# A deferral is not silence. A worktree can churn without real progress (a
# rewritten log, a build touching the same file), so the whole deferral chain ages
# and re-surfaces once per PAUSE_RESURFACE_SECS - the same bounded cadence a
# declared pause uses - labeled as a recheck rather than a wedge.
test_write_deferral_resurfaces_on_the_bounded_cadence() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid wt back
  dir=$(make_case wedge-worktree-resurface); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-churn"; wt="$dir/wt"
  mkdir -p "$wt/src"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\nworktree=%s\n' "$window" "$wt" > "$state/churn.meta"
  printf 'working: implementing\n' > "$state/churn.status"
  sig=$(seen_sig "$state/churn.status"); printf '%s' "$sig" > "$state/.seen-churn_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  back=$(( $(date +%s) - 500 ))
  echo "$back" > "$state/.stale-since-$key"
  set_mtime "$back" "$state/.stale-since-$key"
  # This pane has been deferring on write evidence for 500s already.
  : > "$state/.writing-since-$key"
  set_mtime "$back" "$state/.writing-since-$key"
  printf 'churn\n' > "$wt/src/main.c"

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 \
    FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_pane_observation "$state" "$pid" || { reap "$pid"; fail "a worktree deferral woke individually"; }
  reap "$pid"
  grep -F 'writing its worktree' "$state/.watch-triage.log" >/dev/null || fail "the write-deferral recheck was not recorded"
  grep -F "possible wedge" "$out" >/dev/null && fail "a write-deferral recheck was mislabeled a possible wedge"
  [ -e "$state/.writing-resurfaced-$key" ] || fail "the write-deferral re-surface throttle marker was not recorded"
  [ ! -e "$state/.wedge-escalations-$key" ] || fail "a write-deferral recheck advanced the wedge escalation counter"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the write-deferral recheck failed"
  [ -s "$state/.watch-info" ] || fail "the write-deferral recheck was not batched"
  pass "a write deferral re-surfaces once on the bounded pause cadence, so a churning worktree cannot stay invisible"
}

# The worktree recorded for a secondmate is a provisioned firstmate home, and that
# home runs its OWN supervision inside itself: its watcher beacon, pane hashes and
# heartbeats keep state/ churning whether or not the mate produced anything. Reading
# that as crew progress would quietly relax the kind-agnostic busy-turn backstop from
# the escalation cadence to the hourly recheck for work that produced nothing, so the
# probe must report no evidence and the unchanged schedule must still fire.
test_secondmate_home_supervision_churn_is_not_write_evidence() {
  local dir state fakebin out drain_out capture_file window key sig pid home back
  dir=$(make_busy_observation_case secondmate-home-churn); state="$dir/state"; fakebin="$dir/fakebin"
  local FM_HOME="$dir" FM_CONFIG_OVERRIDE="$dir/config" FM_DATA_OVERRIDE="$dir/data"
  export FM_HOME FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-mate"; home="$dir/mate-home"
  mkdir -p "$home/state"
  printf 'sm-mate\n' > "$home/.fm-secondmate-home"
  printf 'Working... (12.3s)' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=claude\nworktree=%s\n' "$window" "$home" > "$state/mate.meta"
  record_claude_busy "$state" mate
  # An ordinary crew recording a provisioned mate home is the route that actually
  # reaches the probe: a kind=secondmate window of its own is triaged only under a
  # declared pause, and a declared pause takes the bounded recheck cadence instead of
  # the wedge timer. The home marker alone is what excludes the walk, so the exclusion
  # is what this asserts. A busy pane is bounded by its completed-turn age; no turn
  # ever completed here, so the spawn record itself is aged past the bound that routes
  # it into the wedge timer.
  printf 'working: implementing\n' > "$state/mate.status"
  sig=$(seen_sig "$state/mate.status"); printf '%s' "$sig" > "$state/.seen-mate_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  set_mtime "$(( $(date +%s) - 4000 ))" "$state/mate.meta"
  back=$(( $(date +%s) - 500 ))
  echo "$back" > "$state/.stale-since-$key"
  set_mtime "$back" "$state/.stale-since-$key"
  # The only thing written since the idle window opened is the mate home's own
  # supervision bookkeeping.
  printf 'beat\n' > "$home/state/.last-watcher-beat"

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_STALE_ESCALATE_SECS=240 FM_BUSY_TURN_MAX_SECS=1 FM_PAUSE_RESURFACE_SECS=999 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 600 || fail "a mate home's own supervision churn deferred an escalation it must not defer"
  grep -F "stale: $window" "$out" >/dev/null \
    || fail "the mate-home escalation did not print a stale wake: output=$(cat "$out"); queue=$(cat "$state/.wake-queue" 2>/dev/null); triage=$(tail -n 8 "$state/.watch-triage.log" 2>/dev/null)"
  grep -F "possible wedge" "$out" >/dev/null || fail "the mate-home escalation did not flag a possible wedge"
  [ ! -e "$state/.writing-since-$key" ] || fail "a mate's provisioned home was probed as if it were a code tree"
  [ "$(cat "$state/.wedge-escalations-$key" 2>/dev/null || true)" = 1 ] || fail "the mate escalation was not counted"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the mate escalation failed"
  awk -F '\t' -v key="$window" '$3 == "check" && $4 == key && $5 ~ /possible wedge, escalation/ { found=1 } END { exit !found }' "$drain_out" \
    || fail "the mate escalation was not queued"
  pass "a secondmate's own home supervision churn is not crew write evidence, so a pane recording that home keeps the unchanged escalation schedule"
}

# A write deferral is a bounded chain, not a permanent one: its .writing-since
# marker ages the whole chain so a churning worktree still re-surfaces once per
# PAUSE_RESURFACE_SECS. That only holds while the chain belongs to the CURRENT quiet
# stretch, so every path that restarts the idle-window timer must drop it too. The
# reachable case is a pane that deferred on write evidence and later has its timer
# repaired: a long-finished chain would make the first deferral of the new window
# re-surface immediately instead of after a fresh window.
test_timer_repair_drops_a_finished_write_deferral_chain() {
  local dir state fakebin out capture_file window key pane_hash sig pid wt back
  dir=$(make_case wedge-write-chain-timer-repair); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-chain-repair"; wt="$dir/wt"
  mkdir -p "$wt/src"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\nworktree=%s\n' "$window" "$wt" > "$state/chain-repair.meta"
  printf 'working: implementing\n' > "$state/chain-repair.status"
  sig=$(seen_sig "$state/chain-repair.status"); printf '%s' "$sig" > "$state/.seen-chain-repair_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  # A deferral chain left over from an earlier quiet stretch, already well past the
  # bounded re-surface window.
  back=$(( $(date +%s) - 5000 ))
  : > "$state/.writing-since-$key"
  set_mtime "$back" "$state/.writing-since-$key"
  # The idle-window timer is corrupt, so this poll repairs it and opens a NEW quiet
  # window without probing the worktree at all.
  printf 'corrupt\n' > "$state/.stale-since-$key"

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_STALE_ESCALATE_SECS=240 FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  # Check the timer after this watcher completes its pane observation. Startup
  # and the foreground poll can still be running when a short marker wait ends.
  wait_pane_observation "$state" "$pid" \
    || { reap "$pid"; fail "the watcher did not complete its timer-repair observation: $(cat "$out")"; }
  case $(cat "$state/.stale-since-$key" 2>/dev/null) in
    ''|*[!0-9]*) reap "$pid"; fail "the corrupt idle-window timer was not repaired" ;;
  esac
  [ ! -e "$state/.writing-since-$key" ] \
    || { reap "$pid"; fail "an idle-window timer repair kept a finished write-deferral chain"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "the idle-window timer repair enqueued a wake"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional timer-repair watcher stop"

  # The new quiet window now crosses the escalation threshold while the crew writes
  # its worktree. That deferral must get a FRESH re-surface window rather than
  # inheriting the finished chain's age.
  back=$(( $(date +%s) - 500 ))
  echo "$back" > "$state/.stale-since-$key"
  set_mtime "$back" "$state/.stale-since-$key"
  printf 'int main(void) { return 0; }\n' > "$wt/src/main.c"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_STALE_ESCALATE_SECS=240 FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_pane_observation "$state" "$pid"; then
    reap "$pid"
    fail "the first deferral of a new quiet window re-surfaced at once, so it inherited a finished chain: $(cat "$out")"
  fi
  [ ! -s "$out" ] || { reap "$pid"; fail "a fresh write deferral printed a wake reason: $(cat "$out")"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "a fresh write deferral enqueued a wake"; }
  [ -e "$state/.writing-since-$key" ] || { reap "$pid"; fail "the new deferral recorded no chain marker"; }
  [ ! -e "$state/.writing-resurfaced-$key" ] \
    || { reap "$pid"; fail "a fresh write deferral spent its bounded re-surface on the first poll"; }
  reap "$pid"
  pass "an idle-window timer repair drops a finished write-deferral chain, so the next deferral gets a fresh re-surface window"
}

# A classified terminal result ends its prior working interval, so its old
# write-deferral chain is retired with and without execution proof.
test_terminal_first_sight_drops_a_finished_write_deferral_chain() {
  local dir state fakebin out capture_file window key pane_hash sig pid wt back
  dir=$(make_case wedge-write-chain-first-sight); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-chain-firstsight"; wt="$dir/wt"
  mkdir -p "$wt/src"
  printf 'no-mistakes axi run: validating...' > "$capture_file"
  printf 'window=%s\nkind=ship\nworktree=%s\n' "$window" "$wt" > "$state/chain-first.meta"
  printf 'done: implementation complete, ready to validate\n' > "$state/chain-first.status"
  sig=$(seen_sig "$state/chain-first.status"); printf '%s' "$sig" > "$state/.seen-chain-first_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "no-mistakes axi run: validating...")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  back=$(( $(date +%s) - 5000 ))
  : > "$state/.writing-since-$key"
  set_mtime "$back" "$state/.writing-since-$key"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  # A classified terminal result remains quiet during active work, and its
  # finished write-deferral chain must go with the old working interval.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_STALE_ESCALATE_SECS=999 FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_pane_observation "$state" "$pid"; then
    reap "$pid"; fail "the overridden terminal status was not absorbed on first sight: $(cat "$out")"
  fi
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] \
    || { reap "$pid"; fail "the first-sight absorb did not advance the stale suppressor"; }
  [ ! -e "$state/.writing-since-$key" ] \
    || { reap "$pid"; fail "the provably-working first-sight absorb kept a finished write-deferral chain"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional first-sight absorb stop"

  # Same classified terminal result without active work: it stays quiet under
  # fc6fe65f/65d5e7c2 and must still retire the old write-deferral chain.
  rm -f "$state/.stale-$key" "$state/.stale-since-$key"
  printf '1\n' > "$state/.count-$key"
  : > "$state/.writing-since-$key"
  set_mtime "$back" "$state/.writing-since-$key"
  FM_FAKE_CREW_STATE='state: unknown · source: none · no run, no busy pane'
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_STALE_ESCALATE_SECS=999 FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_pane_observation "$state" "$pid" || { reap "$pid"; fail "a classified terminal result re-woke: $(cat "$out")"; }
  [ ! -s "$out" ] || { reap "$pid"; fail "a classified terminal result printed a stale wake"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "a classified terminal result queued a stale wake"; }
  [ ! -e "$state/.writing-since-$key" ] \
    || { reap "$pid"; fail "classified terminal cleanup kept a finished write-deferral chain"; }
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "classified terminal results retire old write-deferral chains with and without active work"
}

# --- triage debug log stays size capped -------------------------------------

test_triage_log_size_cap_accepts_spaced_wc_counts() {
  local dir state fakebin out status_file pid lines i
  dir=$(make_case triage-log-spaced-wc); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  i=1
  while [ "$i" -le 3000 ]; do
    printf 'old line %04d\n' "$i" >> "$state/.watch-triage.log"
    i=$((i + 1))
  done
  cat > "$fakebin/wc" <<'SH'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = "-c" ]; then
  printf '   999999\n'
  exit 0
fi
exit 127
SH
  chmod +x "$fakebin/wc"
  status_file="$state/task.status"
  printf 'working: compiling step 2\n' > "$status_file"
  # Provably working so the no-verb signal is absorbed (which is what writes the
  # triage log line under test).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_WATCH_TRIAGE_LOG_MAX_BYTES=1 "$WATCH" > "$out" &
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "watcher exited for a benign signal while testing log capping: $(cat "$out")"
  fi
  i=0
  while [ "$i" -lt 30 ]; do
    lines=$(awk 'END { print NR + 0 }' "$state/.watch-triage.log")
    [ "$lines" -le 2000 ] && break
    sleep 0.1
    i=$((i + 1))
  done
  [ "$lines" -le 2000 ] || { reap "$pid"; fail "triage log was not capped when wc emitted a spaced byte count (lines=$lines)"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "benign signal enqueued a wake while testing log capping"; }
  reap "$pid"
  pass "triage log capping handles wc byte counts with leading spaces"
}

# A trimmed log falls well under its byte cap, so the next line only appends.
test_triage_log_trim_leaves_room_for_new_lines() {
  local state i before after line
  state="$TMP_ROOT/triage-trim-room"
  mkdir -p "$state"
  i=1
  while [ "$i" -le 3000 ]; do
    printf '[2026-01-01T00:00:00-0600] absorbed benign line %04d padded to the length of a real watcher record, which runs past one hundred and forty bytes\n' "$i" >> "$state/.watch-triage.log"
    i=$((i + 1))
  done
  STATE="$state" FM_WATCH_TRIAGE_LOG_MAX_BYTES=262144 bash -c '
    . "$1/bin/fm-push-transition-lib.sh"
    triage_log "first new line"
    ls -i "$STATE/.watch-triage.log" | cut -d" " -f1 > "$STATE/inode.before"
    triage_log "second new line"
    ls -i "$STATE/.watch-triage.log" | cut -d" " -f1 > "$STATE/inode.after"' _ "$ROOT" ||
    fail "triage log trim harness failed"
  [ "$(wc -c < "$state/.watch-triage.log")" -le $((131072 + 256)) ] ||
    fail "triage log trim left $(wc -c < "$state/.watch-triage.log") bytes, over half its cap"
  read -r before < "$state/inode.before"; read -r after < "$state/inode.after"
  [ "$before" = "$after" ] || fail 'the next triage line rewrote the trimmed log'
  for line in 'first new line' 'second new line'; do
    grep -q "^\[.*\] $line\$" "$state/.watch-triage.log" || fail 'the trimmed triage log lost its newest lines'
  done
  head -n 1 "$state/.watch-triage.log" | grep -q '^\[2026-01-01' || fail 'the trimmed triage log starts with a partial line'
  pass "triage log trim leaves room so later lines only append"
}

# --- process-event delivery -------------------------------------------------
# A durably captured process-event result publishes an ordinary `check` wake on
# the durable queue. The watcher must deliver that queued wake proactively -
# print an actionable reason and exit into the same rewake path every other
# actionable wake uses - rather than leaving it to be found by a manual drain.

# Run the runner against a case home. FM_ROOT_OVERRIDE (exported by the shared
# wake harness to keep the drain's tangle check inert) would otherwise point the
# runner at a root with no installed adapters, and the claim root must stay
# inside the case so nothing here can observe a real home's source ownership.
pe_case() {  # <dir> <command>...
  local dir=$1
  dir=$(cd "$dir" && pwd -P) || return 1
  shift
  (unset FM_ROOT_OVERRIDE
   FM_PROCEVENT_CLAIM_ROOT="$dir/claims" FM_HOME="$dir" "$ROOT/bin/fm-procevent.sh" "$@")
}

# Capture one real process-event result into <dir>'s home, then retire the
# source so the fixture holds exactly the reported end state: one durably
# captured, unhandled, queued result and no remaining poll work.
seed_captured_procevent_result() {  # <dir>
  local dir=$1 i=0
  pe_case "$dir" register lavish delivery-src -- \
    /bin/sh -c 'printf "session:\n  file: /a.html\n  status: waiting\n"' >/dev/null || return 1
  pe_case "$dir" reconcile >/dev/null || return 1
  while [ "$i" -lt 100 ]; do
    [ -s "$dir/state/.wake-queue" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  # The runner publishes that wake BEFORE it releases its claim and exits, so a
  # retire that lands in that gap reads the exiting runner's ownership as
  # uncertain and refuses with "cannot confirm runner identity" - the pipeline
  # saw exactly that under load. Wait, bounded, for the release the publish
  # promises, so retire meets a source nothing owns instead of racing the
  # runner's last milliseconds. The bound keeps a runner that never releases a
  # real failure at retire rather than a hang here.
  i=0
  while [ "$i" -lt 100 ]; do
    [ -e "$dir/claims/delivery-src.claim" ] || break
    sleep 0.1
    i=$((i + 1))
  done
  pe_case "$dir" retire delivery-src >/dev/null || return 1
  [ -s "$dir/state/.wake-queue" ]
}

# The watcher, scoped by FM_HOME rather than FM_STATE_OVERRIDE, so the
# per-cycle reconcile it launches resolves the same home's state.
procevent_watch_bg() {  # <dir> <out>
  local dir=$1 out=$2
  dir=$(cd "$dir" && pwd -P) || return 1
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_PROCEVENT_CLAIM_ROOT="$dir/claims" \
    FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
    FM_POLL=0.2 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
}

test_procevent_captured_result_surfaces_proactively() {
  local dir state out drain_out pid beacon_age
  dir=$(make_case procevent-delivery); state="$dir/state"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  seed_captured_procevent_result "$dir" || fail "the fixture captured no process-event result"
  grep -F "procevent lavish delivery-src 1" "$state/.wake-queue" >/dev/null \
    || fail "the captured result was never published to the durable queue"

  procevent_watch_bg "$dir" "$out"
  pid=$!
  wait_for_exit "$pid" 600 \
    || fail "a healthy watcher never surfaced a durably captured process-event result: $(cat "$out")"
  grep -F "check:" "$out" >/dev/null \
    || fail "the process-event wake was not reported as an actionable check: $(cat "$out")"
  grep -F "procevent:delivery-src:1" "$out" >/dev/null \
    || fail "the actionable reason did not name the queued result: $(cat "$out")"
  beacon_age=$(FM_STATE_OVERRIDE="$state" bash -c \
    '. "$1/bin/fm-wake-lib.sh"; fm_path_age "$2"' _ "$ROOT" "$state/.last-watcher-beat")
  [ "$beacon_age" -lt 60 ] || fail "the surfacing watcher was not a healthy one (beacon age ${beacon_age}s)"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the process-event wake failed"
  grep "$(printf '\tcheck\t')" "$drain_out" | grep -F "procevent lavish delivery-src 1" >/dev/null \
    || fail "the process-event result was not queued for the drain that follows the wake"
  pass "a captured process-event result wakes a healthy watcher proactively, with no manual drain"
}

prepare_interrupted_procevent_retry() {  # <home> <delivery-marker>
  local home=$1 marker=$2 state="$1/state"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    fm_recovery_marker_handling_settled "$2/.watcher-down" interrupted
  ' _ "$ROOT" "$state" || fail "the interrupted delivery did not reopen recovery"
  [ -f "$marker" ] || fail "the first process-event wake did not record its delivery"
  set_mtime "$(( $(date +%s) - 3600 ))" "$marker"
}

test_procevent_unacknowledged_result_redrains_until_handled() {
  local dir state out first_out first_err replay_out replay_err pid before after sequence generation marker
  dir=$(make_case procevent-redrain); state="$dir/state"
  out="$dir/watch.out"; replay_out="$dir/replay.out"; replay_err="$dir/replay.err"
  first_out="$dir/first.out"; first_err="$dir/first.err"
  seed_captured_procevent_result "$dir" || fail "the fixture captured no process-event result"

  procevent_watch_bg "$dir" "$out"
  pid=$!
  wait_for_exit "$pid" 600 || fail "the first proactive wake never happened: $(cat "$out")"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" "$DRAIN" > "$first_out" 2> "$first_err" \
    || fail "drain after the first process-event wake failed: $(cat "$first_err")"
  sequence=$(fm_test_single_wake_sequence "$first_out") || fail "the first drain omitted the result sequence"
  generation=$(fm_test_wake_generation "$first_err")
  [ -n "$generation" ] || fail "the first drain omitted its recovery generation"

  # Recover an interrupted handling turn without acknowledging the result.
  marker="$state/.seen-procevent-$(printf '%s' 'procevent:delivery-src:1' | LC_ALL=C od -An -tx1 | tr -d ' \n')"
  prepare_interrupted_procevent_retry "$dir" "$marker"
  : > "$out"
  procevent_watch_bg "$dir" "$out"
  pid=$!
  wait_for_exit "$pid" 600 \
    || fail "an unacknowledged process-event result was not re-surfaced on re-arm: $(cat "$out")"
  grep -F 'procevent:delivery-src:1' "$out" >/dev/null \
    || fail "the successor did not report the unacknowledged result: $(cat "$out")"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" "$DRAIN" > "$replay_out" 2> "$replay_err" \
    || fail "the successor could not re-drain the unacknowledged process-event result"
  grep "$(printf '\tcheck\t')" "$replay_out" | grep -F 'procevent lavish delivery-src 1' >/dev/null \
    || fail "the successor drain did not re-print the durable process-event row"

  pe_case "$dir" handled delivery-src 1 >/dev/null || fail "could not acknowledge the captured result"
  [ "$(fm_test_single_wake_sequence "$replay_out")" = "$sequence" ] \
    || fail "the replay did not preserve the unacknowledged row"
  generation=$(fm_test_wake_generation "$replay_err")
  [ -n "$generation" ] || fail "the replay drain omitted its recovery generation"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" "$DRAIN" --ack "$sequence" --recovery-generation "$generation" \
    || fail "completed process-event handling could not acknowledge the replay"
  [ ! -s "$state/.wake-queue" ] || fail "acknowledged process-event replay remained durable"

  before=$(awk 'END { print NR + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
  : > "$out"
  procevent_watch_bg "$dir" "$out"
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    fail "a handled process-event result woke the watcher: $(cat "$out")"
  fi
  reap "$pid"
  after=$(awk 'END { print NR + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
  [ "$after" = "$before" ] || fail "a handled result was announced again ($before -> $after queued records)"
  pass "an unacknowledged process-event result re-drains until handling is acknowledged"
}

test_procevent_handled_duplicates_stay_quiet() {
  local dir state out pid n
  dir=$(make_case procevent-handled-duplicates); state="$dir/state"; out="$dir/watch.out"
  mkdir -p "$state/procevent-inbox"
  printf 'session:\n  status: feedback\n' > "$state/procevent-inbox/fixture-src.392.result"
  printf 'lavish\n' > "$state/procevent-inbox/fixture-src.392.adapter"
  # Rows retained from before the enqueue guard, with no watcher seen marker.
  for n in 1 2 3 4 5; do
    printf '1\t%s\tcheck\tprocevent:fixture-src:392\tcheck: procevent lavish fixture-src 392\n' "$n"
  done > "$state/.wake-queue"
  pe_case "$dir" handled fixture-src 392 >/dev/null || fail "could not acknowledge the old result"
  procevent_watch_bg "$dir" "$out"; pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"
    fail "the handled generation woke the watcher: $(cat "$out")"
  fi
  append_wake "$state" check "procevent:fixture-src:393" "check: procevent lavish fixture-src 393" ||
    { reap "$pid"; fail 'cannot queue the next generation'; }
  wait_for_exit "$pid" 600 || fail "the watcher missed the next process-event generation"
  assert_contains "$(cat "$out")" 'procevent:fixture-src:393' 'the next generation was not presented'
  assert_not_contains "$(cat "$out")" 'procevent:fixture-src:392' 'a handled generation returned with the newer one'
  pass 'five legacy rows for a handled generation stay quiet while its successor wakes the watcher'
}

test_procevent_marker_keys_are_injective() {
  local dir state out pid marker_count
  dir=$(make_case procevent-marker-identity); state="$dir/state"; out="$dir/watch.out"
  append_wake "$state" check "procevent:a.b:1" "check: procevent fixture a.b 1"
  append_wake "$state" check "procevent:a_b:1" "check: procevent fixture a_b 1"
  procevent_watch_bg "$dir" "$out"
  pid=$!
  wait_for_exit "$pid" 600 || fail "colliding-looking process-event keys were not surfaced"
  grep -F "procevent:a.b:1" "$out" >/dev/null || fail "the dotted queue key was suppressed"
  grep -F "procevent:a_b:1" "$out" >/dev/null || fail "the underscored queue key was suppressed"
  marker_count=$(find "$state" -maxdepth 1 -name '.seen-procevent-*' -type f | awk 'END { print NR + 0 }')
  [ "$marker_count" = 2 ] || fail "distinct queue keys produced $marker_count seen markers"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2>&1 || fail "marker identity fixture drain failed"
  pass "complete process-event queue keys map to distinct seen markers"
}

test_procevent_pending_result_reminds_after_interval() {
  local dir state out pid marker
  dir=$(make_case procevent-reminder); state="$dir/state"; out="$dir/watch.out"
  mkdir -p "$state/procevent-inbox"
  printf 'session:\n  status: feedback\n' > "$state/procevent-inbox/delivery-src.1.result"
  printf 'lavish\n' > "$state/procevent-inbox/delivery-src.1.adapter"
  printf 'worker-closed\n' > "$state/procevent-inbox/delivery-src.1.owner-task"
  touch -t 202001010000 "$state/procevent-inbox/delivery-src.1.result"
  marker="$state/.seen-procevent-$(printf '%s' 'procevent:delivery-src:1' | od -An -tx1 | tr -d ' \n')"
  [ ! -s "$state/.wake-queue" ] || fail "reminder fixture unexpectedly has a queued wake"
  procevent_watch_bg "$dir" "$out"; pid=$!
  wait_for_exit "$pid" 600 || fail "old unhandled result did not wake the watcher"
  grep -F 'process-event result captured: procevent:delivery-src:1' "$out" >/dev/null \
    || fail "reminder did not identify the pending result: $(cat "$out")"
  [ "$(FM_STATE_OVERRIDE="$state" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_path_age "$2"' _ "$ROOT" "$marker")" -lt 60 ] \
    || fail "reminder did not reset its deduplication interval"
  pass "unhandled process-event results wake again after the reminder interval"
}

# The reason line is the headline firstmate reads before the payload. Every
# procevent:* key used to surface as "process-event result captured", which
# presents a source that is collecting NOTHING as a healthy capture - the exact
# shape of the incident these wakes exist to expose. These assertions read the
# reason the watcher actually printed, so a typo in either classifying glob
# fails here instead of silently falling back to the healthy-looking headline.
surface_once() {  # <dir> <out> [limit-ticks]: run one watcher to its wake, return its status
  local dir=$1 out=$2 limit=${3:-100} pid
  procevent_watch_bg "$dir" "$out"
  pid=$!
  wait_for_exit "$pid" "$limit"
}

test_procevent_remote_handled_row_stays_quiet() {
  local dir state out
  dir=$(make_case procevent-remote-receipt); state="$dir/state"; out="$dir/watch.out"
  mkdir -p "$state/procevent-inbox"
  : > "$state/procevent-inbox/remote-reply-fixture.1.result"
  printf 'remote-reply\n' > "$state/procevent-inbox/remote-reply-fixture.1.adapter"
  pe_case "$dir" handled remote-reply-fixture 1 >/dev/null \
    || fail "could not acknowledge the earlier capture"
  append_wake "$state" check procevent:remote-reply-fixture:1 "check: procevent remote-reply remote-reply-fixture 1"
  append_wake "$state" check procevent:remote-reply-fixture:2 "check: procevent remote-reply remote-reply-fixture 2"
  surface_once "$dir" "$out" 600 || fail "the pending remote result did not wake the watcher: $(cat "$out")"
  assert_grep 'process-event result captured: procevent:remote-reply-fixture:2' "$out" \
    "the watcher did not name the pending remote result"
  assert_no_grep 'procevent:remote-reply-fixture:1' "$out" "the handled remote result woke the watcher"
  pass "a queued remote reply with a handled receipt stays quiet"
}

test_procevent_headlines_classify_queue_keys() {
  local dir state out
  dir=$(make_case procevent-headline-captured); state="$dir/state"; out="$dir/watch.out"
  append_wake "$state" check "procevent:cap-src:1" "check: procevent lavish cap-src 1"
  surface_once "$dir" "$out" || fail "a captured-result key was not surfaced: $(cat "$out")"
  grep -F "check: process-event result captured: procevent:cap-src:1" "$out" >/dev/null \
    || fail "a captured result did not surface under its own headline: $(cat "$out")"
  ! grep -F "source stranded" "$out" >/dev/null \
    || fail "a captured result was headlined as a strand: $(cat "$out")"
  ! grep -F "failed to start" "$out" >/dev/null \
    || fail "a captured result was headlined as a failed start: $(cat "$out")"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2>&1 || fail "captured headline fixture drain failed"

  dir=$(make_case procevent-headline-stranded); state="$dir/state"; out="$dir/watch.out"
  append_wake "$state" check "procevent:str-src:stranded:tok-1" "check: process-event source str-src is registered but nothing can arm it"
  surface_once "$dir" "$out" || fail "a stranded key was not surfaced: $(cat "$out")"
  grep -F "check: process-event source stranded: procevent:str-src:stranded:tok-1" "$out" >/dev/null \
    || fail "a stranded source did not surface under its own headline: $(cat "$out")"
  ! grep -F "result captured" "$out" >/dev/null \
    || fail "a stranded source was headlined as a captured result: $(cat "$out")"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2>&1 || fail "stranded headline fixture drain failed"

  dir=$(make_case procevent-headline-joined); state="$dir/state"; out="$dir/watch.out"
  append_wake "$state" check "procevent:cap2-src:1" "check: procevent lavish cap2-src 1"
  append_wake "$state" check "procevent:str2-src:stranded:tok-2" "check: process-event source str2-src is registered but nothing can arm it"
  surface_once "$dir" "$out" || fail "a mixed cycle was not surfaced: $(cat "$out")"
  grep -F "check: process-event result captured: procevent:cap2-src:1; process-event source stranded: procevent:str2-src:stranded:tok-2" "$out" >/dev/null \
    || fail "a cycle with a capture and a strand did not carry both headlines joined: $(cat "$out")"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2>&1 || fail "joined headline fixture drain failed"
  pass "process-event queue keys surface under their own headlines"
}

# Delivery, not queue rows, is what proves a launch-failure episode reaches
# firstmate. The watcher remembers every procevent key it has surfaced for
# good, so reconcile keys each episode with a fresh suffix beyond the
# registration identity: this test would fail if a second episode reused the
# first one's key, because the watcher would keep polling and never wake.
test_procevent_launch_failed_episodes_are_each_delivered() {
  local dir state out status
  dir=$(make_case procevent-launch-failed-episodes); state="$dir/state"; out="$dir/watch.out"
  append_wake "$state" check "procevent:lf-src:launch-failed:1-2-100-7" \
    "check: process-event source lf-src is registered but its launch did not prove it took the claim"
  surface_once "$dir" "$out" || fail "a launch-failed key was not surfaced: $(cat "$out")"
  grep -F "check: process-event source failed to start: procevent:lf-src:launch-failed:1-2-100-7" "$out" >/dev/null \
    || fail "a failed launch did not surface under its own headline: $(cat "$out")"
  ! grep -F "result captured" "$out" >/dev/null \
    || fail "a failed launch was headlined as a captured result: $(cat "$out")"
  ack_stopped_cycle "$state" >/dev/null || fail "launch-failed fixture could not be handled and acknowledged"

  # The same key again is what a registration-identity-only key would produce
  # for the next episode: already surfaced, so the process-event surface never
  # delivers it under its headline again. A fresh watcher still recovers the
  # unacknowledged queue row through the generic `check: rearm-resurface`
  # path (the contract test_procevent_unacknowledged_result_redrains_until_handled
  # proves), so what this asserts is the headline, not silence.
  append_wake "$state" check "procevent:lf-src:launch-failed:1-2-100-7" \
    "check: process-event source lf-src is registered but its launch did not prove it took the claim"
  : > "$out"
  status=0
  surface_once "$dir" "$out" 30 || status=$?
  case "$status" in
    124) ;;
    0)
      # The one wake this tolerates is the recovery path named above, by its
      # exact reason line. A wake for any other reason would mean either that
      # the ordinary surface delivered the repeated key after all, or that
      # something unrelated fired inside the window - and both are failures of
      # exactly what this test guards, so neither may pass as "recovery".
      grep -F 'check: rearm-resurface' "$out" >/dev/null \
        || fail "an already-surfaced launch-failed key woke the watcher, and the reason was not the one tolerated recovery path (expected the exact line 'check: rearm-resurface'; if that path was reworded, update this expectation, do not restore the strict silence check): $(cat "$out")"
      ;;
    *) fail "the watcher failed on an already-surfaced launch-failed key (status $status): $(cat "$out")" ;;
  esac
  ! grep -F "failed to start: procevent:lf-src:launch-failed:1-2-100-7" "$out" >/dev/null \
    || fail "an already-surfaced launch-failed key was delivered again under its headline: $(cat "$out")"
  ack_stopped_cycle "$state" >/dev/null || fail "repeated-key fixture could not be handled and acknowledged"

  # A later episode of the same registration carries the same identity under a
  # fresh suffix, and that one must be delivered.
  append_wake "$state" check "procevent:lf-src:launch-failed:1-2-160-9" \
    "check: process-event source lf-src is registered but its launch did not prove it took the claim"
  : > "$out"
  surface_once "$dir" "$out" || fail "a second launch-failure episode was not surfaced: $(cat "$out")"
  grep -F "check: process-event source failed to start: procevent:lf-src:launch-failed:1-2-160-9" "$out" >/dev/null \
    || fail "a second launch-failure episode did not surface under its own headline: $(cat "$out")"
  ack_stopped_cycle "$state" >/dev/null || fail "second episode fixture could not be handled and acknowledged"
  pass "every launch-failure episode is delivered under the failed-to-start headline"
}

install_marker_mv_fault() {  # <dir>
  local dir=$1
  REAL_MV=$(command -v mv)
  export REAL_MV
  cat > "$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
dest=${!#}
case "$dest" in
  */.seen-procevent-*)
    case "${FM_MARKER_MV_MODE:-}" in
      pause)
        printf '1\n' > "$FM_MARKER_MV_READY"
        while [ ! -e "$FM_MARKER_MV_RELEASE" ]; do sleep 0.02; done
        ;;
      kill-before) kill -KILL "$PPID"; exit 1 ;;
      kill-after) "$REAL_MV" "$@" || exit; kill -KILL "$PPID"; exit 1 ;;
      fail) exit 1 ;;
    esac
    ;;
esac
exec "$REAL_MV" "$@"
SH
  chmod +x "$dir/fakebin/mv"
}

test_procevent_surface_serializes_with_drain() {
  local dir state out drain_out ready release pid drain_pid
  dir=$(make_case procevent-drain-race); state="$dir/state"; out="$dir/watch.out"
  drain_out="$dir/drain.out"; ready="$dir/marker-ready"; release="$dir/marker-release"
  append_wake "$state" check "procevent:drain-race:1" "check: procevent fixture drain-race 1"
  install_marker_mv_fault "$dir"
  FM_MARKER_MV_MODE=pause FM_MARKER_MV_READY="$ready" FM_MARKER_MV_RELEASE="$release" \
    procevent_watch_bg "$dir" "$out"
  pid=$!
  wait_numeric_file "$ready" 100 || fail "the watcher never reached its marker commit boundary"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" &
  drain_pid=$!
  wait_live "$drain_pid" 10 || fail "a concurrent drain split the surfacing transition"
  [ -s "$state/.wake-queue" ] || fail "the concurrent drain consumed the record before marker commit"
  touch "$release"
  wait "$pid" || fail "the paused watcher did not finish surfacing"
  wait "$drain_pid" || fail "the concurrent drain failed after surfacing committed"
  grep -F "procevent:drain-race:1" "$drain_out" >/dev/null \
    || fail "the serialized drain lost the process-event record"
  pass "queue revalidation, proactive output, and marker commit serialize with drain"
}

test_procevent_surface_crash_boundaries() {
  local dir state out fifo pid reader marker exit_status replay_err sequence generation
  dir=$(make_case procevent-output-fail); state="$dir/state"; out="$dir/watch.out"; fifo="$dir/output.fifo"
  append_wake "$state" check "procevent:output-fail:1" "check: procevent fixture output-fail 1"
  mkfifo "$fifo"
  sh -c ': < "$1"' _ "$fifo" & reader=$!
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_PROCEVENT_CLAIM_ROOT="$dir/claims" \
    FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" FM_POLL=0.2 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$fifo" &
  pid=$!
  wait "$reader" || true
  wait_for_exit "$pid" 600
  exit_status=$?
  [ "$exit_status" -ne 124 ] || fail "the watcher survived a failed actionable output write"
  marker=$(find "$state" -maxdepth 1 -name '.seen-procevent-*' -type f | head -1)
  [ -z "$marker" ] || fail "failed output committed a suppression marker"
  [ -s "$state/.wake-queue" ] || fail "failed output consumed the durable queue record"
  procevent_watch_bg "$dir" "$out"; pid=$!
  wait_for_exit "$pid" 600 || fail "the record was not replayable after output failure"
  grep -F "procevent:output-fail:1" "$out" >/dev/null || fail "output failure lost proactive replay"

  dir=$(make_case procevent-before-marker); state="$dir/state"; out="$dir/watch.out"
  append_wake "$state" check "procevent:before-marker:1" "check: procevent fixture before-marker 1"
  install_marker_mv_fault "$dir"
  FM_MARKER_MV_MODE=kill-before procevent_watch_bg "$dir" "$out"; pid=$!
  wait_for_exit "$pid" 600
  exit_status=$?
  [ "$exit_status" -ne 124 ] || fail "the watcher survived the injected pre-marker crash"
  grep -F "procevent:before-marker:1" "$out" >/dev/null || fail "the pre-marker crash happened before output"
  marker=$(find "$state" -maxdepth 1 -name '.seen-procevent-*' -type f | head -1)
  [ -z "$marker" ] || fail "a pre-marker crash committed suppression"
  procevent_watch_bg "$dir" "$out.replay"; pid=$!
  wait_for_exit "$pid" 600 || fail "a pre-marker crash was not replayable"

  dir=$(make_case procevent-after-marker); state="$dir/state"; out="$dir/watch.out"
  mkdir -p "$state/procevent-inbox"
  printf 'session:\n  status: feedback\n' > "$state/procevent-inbox/after-marker.1.result"
  printf 'lavish\n' > "$state/procevent-inbox/after-marker.1.adapter"
  append_wake "$state" check "procevent:after-marker:1" "check: procevent fixture after-marker 1"
  sequence=$(fm_test_single_wake_sequence "$state/.wake-queue") || fail "the fixture did not publish its result"
  install_marker_mv_fault "$dir"
  FM_MARKER_MV_MODE=kill-after procevent_watch_bg "$dir" "$out"; pid=$!
  wait_for_exit "$pid" 600
  exit_status=$?
  [ "$exit_status" -ne 124 ] || fail "the watcher survived the injected post-marker crash"
  grep -F "procevent:after-marker:1" "$out" >/dev/null || fail "the post-marker crash lost actionable output"
  marker=$(find "$state" -maxdepth 1 -name '.seen-procevent-*' -type f | head -1)
  [ -n "$marker" ] || fail "the post-marker crash did not reach marker commit"
  prepare_interrupted_procevent_retry "$dir" "$marker"
  procevent_watch_bg "$dir" "$out.replay"; pid=$!
  wait_for_exit "$pid" 600 \
    || fail "an unacknowledged delivered record was not re-surfaced on re-arm: $(cat "$out.replay")"
  grep -F 'procevent:after-marker:1' "$out.replay" >/dev/null \
    || fail "the successor did not announce the delivered-but-unacknowledged result: $(cat "$out.replay")"
  replay_err="$out.replay.err"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out.replay.drain" 2> "$replay_err" \
    || fail "post-marker successor drain failed"
  grep "$(printf '\tcheck\t')" "$out.replay.drain" | grep -F 'procevent fixture after-marker 1' >/dev/null \
    || fail "post-marker successor did not re-drain the durable record"
  [ "$(fm_test_single_wake_sequence "$out.replay.drain")" = "$sequence" ] \
    || fail "post-marker replay changed the unacknowledged row"
  generation=$(fm_test_wake_generation "$replay_err")
  [ -n "$generation" ] || fail "post-marker replay omitted its acknowledgement boundary"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack "$sequence" --recovery-generation "$generation" \
    || fail "post-marker replay acknowledgement failed"
  [ ! -s "$state/.wake-queue" ] || fail "post-marker acknowledgement left the durable record queued"
  pass "surfacing failures replay until post-handling acknowledgement"
}

test_procevent_marker_failure_exits_and_replays() {
  local dir state out pid marker output_count
  dir=$(make_case procevent-marker-failure); state="$dir/state"; out="$dir/watch.out"
  append_wake "$state" check "procevent:marker-failure:1" "check: procevent fixture marker-failure 1"
  install_marker_mv_fault "$dir"
  FM_MARKER_MV_MODE=fail procevent_watch_bg "$dir" "$out"
  pid=$!
  wait_for_exit "$pid" 600 || fail "marker failure did not end the actionable watcher cycle successfully"
  output_count=$(grep -Fc "procevent:marker-failure:1" "$out" || true)
  [ "$output_count" = 1 ] || fail "marker failure printed the actionable reason $output_count times"
  marker=$(find "$state" -maxdepth 1 -name '.seen-procevent-*' -type f | head -1)
  [ -z "$marker" ] || fail "marker failure committed suppression"
  [ ! -e "$state/.wake-queue.lock" ] && [ ! -L "$state/.wake-queue.lock" ] \
    || fail "marker failure left the queue lock held"
  procevent_watch_bg "$dir" "$out.replay"
  pid=$!
  wait_for_exit "$pid" 600 || fail "marker failure did not leave the durable record replayable"
  grep -F "procevent:marker-failure:1" "$out.replay" >/dev/null \
    || fail "marker failure lost the later proactive replay"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2>&1 || fail "marker-failure fixture drain failed"
  pass "marker failure exits through the shared wake owner, releases its lock, and replays later"
}

# --- heartbeat: no-change absorbed, backstop surfaces a missed status --------

test_heartbeat_no_change_absorbed() {
  local dir state fakebin out pid i sig
  dir=$(make_case heartbeat-absorb); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  printf 'working: routine heartbeat history\n' > "$state/routine.status"
  sig=$(seen_sig "$state/routine.status"); printf '%s' "$sig" > "$state/.seen-routine_status"
  # A quiet fleet with a fast heartbeat cadence.
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=1 "$WATCH" > "$out" &
  pid=$!
  if ! wait_poll_cycle "$state" "$pid"; then
    reap "$pid"; fail "watcher exited for a no-change heartbeat (should absorb): $(cat "$out")"
  fi
  # The heartbeat fires on the first poll whose .last-heartbeat has aged past
  # FM_HEARTBEAT, which need not be the first completed cycle, so wait for the
  # absorbed heartbeat itself rather than assuming one cycle produced it.
  i=0
  while [ "$i" -lt 200 ]; do
    [ "$(cat "$state/.heartbeat-streak" 2>/dev/null || echo 0)" -ge 1 ] && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
    i=$((i + 1))
  done
  [ ! -s "$out" ] || fail "no-change heartbeat printed a wake reason: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "no-change heartbeat enqueued a durable wake record"
  [ "$(cat "$state/.heartbeat-streak" 2>/dev/null || echo 0)" -ge 1 ] || fail "heartbeat backoff streak did not advance while absorbing"
  [ "$(status_presentation_marker_offset "$state/.hb-surfaced-routine" "$state/routine.status")" = \
    "$(size_of "$state/routine.status")" ] \
    || fail "routine heartbeat classification did not commit its captured endpoint"
  reap "$pid"
  pass "a heartbeat with no captain-relevant change is absorbed and backs off the cadence"
}

test_heartbeat_backstop_surfaces_a_masked_status() {
  local dir state fakebin out sig pid
  dir=$(make_case heartbeat-masked); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  # Same miss as below, but the captain-relevant event is followed by a routine
  # append, so its last line reads benign. The backstop must still catch it.
  printf 'working: setup\nneeds-decision: pick A or B\nworking: tidying the branch\n' \
    > "$state/miss.status"
  sig=$(seen_sig "$state/miss.status"); printf '%s' "$sig" > "$state/.seen-miss_status"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=1 "$WATCH" > "$out" &
  pid=$!
  wait_for_due_delivery "$state" "$pid" 600 \
    || fail "heartbeat backstop missed a decision hidden behind a later working: line"
  grep -Fx "heartbeat" "$out" >/dev/null || fail "backstop did not exit with a heartbeat wake"
  [ "$(status_presentation_marker_offset "$state/.hb-surfaced-miss" "$state/miss.status")" = \
    "$(size_of "$state/miss.status")" ] \
    || fail "backstop did not record the masked status as surfaced through its end"
  pass "the heartbeat backstop surfaces a captain event hidden behind a later routine append"
}

test_heartbeat_backstop_surfaces_unsurfaced_status() {
  local dir state fakebin out drain_out sig pid
  dir=$(make_case heartbeat-backstop); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  # A captain-relevant status whose .seen-* signature ALREADY matches (so the
  # per-poll signal scan stays quiet) but which was never surfaced (no
  # .hb-surfaced-* marker). This stands in for a per-wake-path miss; the heartbeat
  # fleet-scan backstop must catch it and wake firstmate.
  printf 'done: PR https://example.test/pr/5\n' > "$state/miss.status"
  sig=$(seen_sig "$state/miss.status"); printf '%s' "$sig" > "$state/.seen-miss_status"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=1 "$WATCH" > "$out" &
  pid=$!
  wait_for_due_delivery "$state" "$pid" 600 || fail "heartbeat backstop did not surface an unsurfaced captain-relevant status"
  grep -Fx "heartbeat" "$out" >/dev/null || fail "backstop did not exit with a heartbeat wake"
  [ "$(status_presentation_marker_offset "$state/.hb-surfaced-miss" "$state/miss.status")" = \
    "$(size_of "$state/miss.status")" ] \
    || fail "backstop did not record the status as surfaced through its end (would re-fire next heartbeat)"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the backstop heartbeat failed"
  grep "$(printf '\theartbeat\t')" "$drain_out" >/dev/null || fail "backstop heartbeat was not queued"
  pass "heartbeat backstop fail-safe surfaces a captain-relevant status the per-wake path missed"
}

# --- beacon stays fresh while absorbing -------------------------------------

test_beacon_stays_fresh_while_absorbing() {
  local dir state fakebin out status_file pid m1 m2 now
  dir=$(make_case beacon-fresh); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'working: a\n' > "$status_file"
  # Provably working so the working: notes are absorbed (the path that must keep the
  # beacon fresh).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  # Wait on the beacon itself rather than a fixed liveness budget: the watcher's
  # bounded startup can outlast a short wait, and reading an absent beacon would
  # report a missing beacon that simply had not been written yet.
  wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "watcher exited while absorbing the first benign signal"; }
  m1=$(file_mtime "$state/.last-watcher-beat")
  # A second benign signal keeps it absorbing; the beacon must keep advancing.
  printf 'working: b\n' >> "$status_file"
  wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "watcher exited while absorbing a second benign signal"; }
  m2=$(file_mtime "$state/.last-watcher-beat")
  now=$(date +%s)
  if [ -z "$m1" ] || [ -z "$m2" ]; then
    reap "$pid"
    fail "watcher beacon missing while absorbing"
  fi
  [ "$m2" -ge "$m1" ] || { reap "$pid"; fail "beacon mtime regressed while absorbing"; }
  [ "$(( now - m2 ))" -lt 10 ] || { reap "$pid"; fail "beacon went stale while absorbing (age $(( now - m2 ))s)"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "absorbing benign signals enqueued a wake"; }
  reap "$pid"
  pass "the liveness beacon stays fresh while the watcher absorbs benign wakes (fm-guard never false-alarms)"
}

# --- afk coherence: the daemon owns triage; the watcher does not double-triage ---

test_afk_signal_records_heartbeat_endpoint() {
  local dir state fakebin out status_file pid
  dir=$(make_case afk-heartbeat-endpoint); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; status_file="$state/task.status"
  printf 'needs-decision: choose release target\nworking: preparing both targets\n' > "$status_file"
  date '+%s' > "$state/.afk"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_due_delivery "$state" "$pid" 600 || fail "afk watcher did not hand the actionable signal to the daemon"
  [ "$(status_presentation_marker_offset "$state/.hb-surfaced-task" "$status_file")" = \
    "$(size_of "$status_file")" ] \
    || fail "afk signal did not record the endpoint handed to the daemon"
  unset FM_FAKE_CREW_STATE
  pass "an afk signal records its captured heartbeat endpoint"
}

test_afk_routine_progress_stays_quiet() {
  local dir state fakebin out status_file pid
  dir=$(make_case afk-coherence); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'working: routine note\n' > "$status_file"
  date '+%s' > "$state/.afk"   # away mode: the supervise-daemon owns triage
  # fc6fe65f keeps routine progress quiet in both attended and away modes.
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "away-mode routine progress re-woke: $(cat "$out")"; }
  [ ! -s "$out" ] || { reap "$pid"; fail "away-mode routine progress printed a wake"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "away-mode routine progress queued a wake"; }
  [ -s "$state/.seen-task_status" ] || { reap "$pid"; fail "away-mode routine progress was not classified"; }
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "routine progress stays quiet while the away daemon owns eligible wakes"
}

# A paused pane can first appear as a changed hash. In AFK mode that initial path
# must still hand off the plain window identity to the daemon, rather than running
# the normal-mode pause re-surface and decorating the stale identity.


# --- the away-posture record: captain-held items are never rechecked ----------
# While state/.afk-contract exists (bin/fm-afk-contract.sh) nobody is there to
# answer a captain-held item and the return brief lists it, so every stale path
# absorbs such a pane silently: the declared-wait cadence, the live-agent first
# sight, the backlog-hold bound, and the daemon-owned one-shot handoff. Archiving
# the record restores the ordinary bounded recheck, so the rule is the record's,
# not a lost alarm.

test_captain_held_never_rechecked_while_away_record_exists() {
  local dir state fakebin out capture_file statusf window key pane_hash sig pid back
  dir=$(make_case away-record-held-secondmate); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/secondmate-hold.status"
  window="test:fm-secondmate-hold"
  printf 'idle awaiting the captain\n' > "$capture_file"
  printf 'window=%s\nkind=secondmate\n' "$window" > "$state/secondmate-hold.meta"
  printf 'captain-held [key=route]: tracked by task-decision-route\n' > "$statusf"
  back=$(( $(date +%s) - 500 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-secondmate-hold_status"
  key=$(printf '%s' "$window" | tr '.:/' '___')
  pane_hash=$(hash_text "idle awaiting the captain")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  write_away_record "$state"
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'
  # Phase A: the record exists, the hold is well past the cadence, and the
  # watcher still absorbs it across whole poll cycles: no wake, no throttle.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_pane_observation "$state" "$pid" || ! wait_pane_observation "$state" "$pid"; then
    reap "$pid"; fail "watcher rechecked a captain-held item while the away-posture record exists: $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "a captain-held recheck was printed while the away-posture record exists"
  [ ! -s "$state/.wake-queue" ] || fail "a captain-held recheck was queued while the away-posture record exists"
  [ ! -e "$state/.paused-resurfaced-$key" ] || fail "the recheck throttle was armed for an item that must never be rechecked: triage=$(cat "$state/.watch-triage.log" 2>/dev/null)"
  grep -F 'never rechecked while the away-posture record exists' "$state/.watch-triage.log" >/dev/null \
    || fail "the silent absorb did not name the away-posture rule in the triage log"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional phase-A stop"
  # Phase B: archiving the record (the return) restores the bounded recheck.
  archive_away_record "$state"
  : > "$out"
  printf '%s\n' "$(( $(date +%s) - 3600 ))" > "$state/.last-info-summary"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 600 || { reap "$pid"; fail "archiving the away-posture record did not restore the captain-held recheck"; }
  grep -F 'check: informational summary:' "$out" >/dev/null || fail "the restored recheck was not summarized: $(cat "$out")"
  grep -F 'captain-held [key=route]: tracked by task-decision-route' "$state/.watch-triage.log" >/dev/null \
    || fail "the restored recheck did not identify the held decision in its detail"
  unset FM_FAKE_CREW_STATE
  pass "a captain-held item is never rechecked while the away-posture record exists, and the recheck returns once the record is archived"
}

# Quiet mode's record is a present captain (bin/fm-afk-contract.sh AWAY OR
# QUIET), so it silences nothing: the same hold is rechecked with that record
# live, both on the watcher's own cadence and through the one-shot handoff a
# running quiet daemon owns.
write_quiet_record() {  # <state>
  if ! FM_HOME="$(dirname "$1")" FM_STATE_OVERRIDE="$1" FM_AFK_MODE=quiet "$ROOT/bin/fm-afk-contract.sh" enter --words 'keep routine wakes off my main' >/dev/null 2>&1; then
    fail "could not write quiet mode's record in $1"
  fi
}



test_live_captain_held_first_sight_silenced_by_away_record() {
  local dir state fakebin out capture_file statusf window key sig pid
  dir=$(make_case away-record-held-live); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/held-live.status"
  window="test:fm-held-live"
  printf 'parked at the decision gate\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=claude\nbackend=tmux\n' "$window" > "$state/held-live.meta"
  printf 'captain-held [key=route]: tracked by task-decision-route\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held-live_status"
  key=$(printf '%s' "$window" | tr '.:/' '___')
  write_away_record "$state"
  # A LIVE agent at the gate: without the record pause_state_class answers none
  # and the first sight surfaces (test_exited_waits_keep_cadence_and_live_waits_stay_quiet).
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=claude \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_pane_observation "$state" "$pid" || ! wait_pane_observation "$state" "$pid" || ! wait_pane_observation "$state" "$pid"; then
    reap "$pid"; fail "a live captain-held pane surfaced on first sight while the away-posture record exists: $(cat "$out")"
  fi
  [ ! -s "$state/.wake-queue" ] || fail "a live captain-held pane was queued while the away-posture record exists"
  [ -e "$state/.stale-$key" ] || fail "the silenced first sight did not advance the stale suppressor"
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "a live captain-held pane is absorbed on first sight while the away-posture record exists"
}

test_backlog_hold_never_rechecked_while_away_record_exists() {
  local dir out capture wakes
  command -v tasks-axi >/dev/null 2>&1 \
    || { echo "skip: tasks-axi not found (away-record backlog hold)"; return 0; }
  dir=$(make_hold_home away-record-backlog-hold 'done: PR https://example.test/pr/9 checks green' hold) \
    || fail "could not build the backlog-hold fixture"
  out="$dir/watch.out"; capture="$dir/pane.txt"
  write_away_record "$dir/state"
  # Without the record the FIRST sight of a held delivery alarms
  # (test_stale_churn_without_a_captain_call_still_alarms and its siblings). With
  # it, even the first sight and every later hash are absorbed.
  hold_watch_churn "$dir" "$out" "$capture" 'held delivery, pane tick' 3 \
    || fail "watcher exited while churning a backlog-held delivery under the away-posture record: $(cat "$out")"
  wakes=$(hold_stale_wakes "$dir/state")
  [ "$wakes" -eq 0 ] || fail "a backlog-held delivery was rechecked $wakes time(s) while the away-posture record exists"
  pass "a delivery the captain already holds is never rechecked while the away-posture record exists"
}

test_afk_one_shot_never_hands_off_captain_held_under_away_record() {
  local dir state fakebin out capture_file statusf window key sig pid
  dir=$(make_case away-record-held-afk-oneshot); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/held-afk.status"
  window="test:fm-held-afk"
  printf 'idle awaiting the captain\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=claude\nbackend=tmux\n' "$window" > "$state/held-afk.meta"
  printf 'captain-held [key=route]: tracked by task-decision-route\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held-afk_status"
  key=$(printf '%s' "$window" | tr '.:/' '___')
  date '+%s' > "$state/.afk"
  write_away_record "$state"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=claude \
    FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_pane_observation "$state" "$pid" || ! wait_pane_observation "$state" "$pid" || ! wait_pane_observation "$state" "$pid"; then
    reap "$pid"; fail "the daemon-owned one-shot handed off a captain-held pane while the away-posture record exists: $(cat "$out")"
  fi
  [ ! -s "$state/.wake-queue" ] || fail "the daemon-owned one-shot queued a captain-held pane while the away-posture record exists"
  [ ! -e "$state/.paused-resurfaced-$key" ] \
    || fail "the silenced one-shot armed a captain-held recheck"
  reap "$pid"
  pass "the daemon-owned one-shot never hands off a captain-held pane while the away-posture record exists"
}

# --- declared waits are condition-aware: `until <UTC ISO 8601>` --------------
test_slow_pause_resume_keeps_polling() (
  local mode dir state script start elapsed watcher='' release result pattern
  mode=${1:-send}
  dir=$(bg_job_paused_case "slow-pause-$mode" 'paused [at=100]: until 2000-01-01T00:00Z')
  state="$dir/state"
  touch "$state/.last-check" "$state/.last-heartbeat"
  mkdir -p "$dir/bin"
  ln -s "$ROOT"/bin/* "$dir/bin/"
  if [ -n "${FM_TEST_WATCH_OVERRIDE:-}" ]; then
    ln -sfn "$FM_TEST_WATCH_OVERRIDE" "$dir/bin/fm-watch.sh"
  fi
  # Exercise pause routing with a stable admission verdict independent of host load.
  rm -- "$dir/bin/fm-inactive-reconcile.sh" "$dir/bin/fm-tasks-axi.sh" "$dir/bin/fm-capacity.sh"
  cat > "$dir/bin/fm-capacity.sh" <<'SH'
#!/usr/bin/env bash
[ "$1" = --admit ] && [ "$2" = --task-brief ]
SH
  cat > "$dir/bin/fm-inactive-reconcile.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$dir/bin/fm-tasks-axi.sh" <<'SH'
#!/usr/bin/env bash
case "$*" in
  'list --state held --fields hold_kind --limit 1000000') printf 'tasks[0]{id,state,kind,repo,title,hold_kind}:\n' ;;
  'work continuations --poll') printf '{"tasks":[],"primary_tasks":[]}\n' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$dir/bin/fm-inactive-reconcile.sh" "$dir/bin/fm-tasks-axi.sh" "$dir/bin/fm-capacity.sh"
  printf 'window=test:fm-parked\npark_phase=parked\n' > "$state/parked.parked"
  script=fm-send.sh
  case "$mode" in
    retry)
      script=fm-control.sh
      printf 100 > "$state/.pause-notice-parked"
      touch -t 202001010000 "$state/.pause-notice-parked"
      ;;
    general)
      script=fm-control.sh
      printf 'park_cause=general-pause\n' >> "$state/parked.parked"
      printf 'working [at=100]: interrupted work\n' > "$state/parked.status"
      printf '%s' "$(seen_sig "$state/parked.status")" > "$state/.seen-parked_status"
      ;;
  esac
  rm -- "$dir/bin/$script"
  cat > "$dir/bin/$script" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_HOME/attempts"
for ((i=0; i<600; i++)); do
  [ ! -e "$FM_HOME/release" ] || break
  sleep 0.1
done
: > "$FM_HOME/operation-returned"
if [ -e "$FM_HOME/permit" ]; then
  rm -f -- "$FM_STATE_OVERRIDE/parked.parked"
  exit 0
fi
printf 'specific launch refusal\n' >&2
exit 1
SH
  chmod +x "$dir/bin/$script"
  release="$dir/release"
  trap 'touch "$release"; if [ -n "$watcher" ]; then reap "$watcher"; fi' EXIT
  start_watch() {
    PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_CONFIG_OVERRIDE="$dir/config" FM_DATA_OVERRIDE="$dir/data" \
      FM_STATE_OVERRIDE="$state" FM_WATCH_HANDLING_SUCCESSOR=1 FM_TASK_INBOX_GRACE_SECS=60 \
      FM_FAKE_TMUX_WINDOW=test:fm-parked FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
      FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
      FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
      "$dir/bin/fm-watch.sh" >> "$dir/watch.out" 2>&1 &
    watcher=$!
  }
  clock_ms() { python3 -c 'import time; print(time.monotonic_ns() // 1000000)'; }
  start_watch
  for _ in {1..200}; do [ ! -s "$dir/attempts" ] || break; sleep 0.1; done
  [ -s "$dir/attempts" ] || fail "$mode: no resume operation started: $(cat "$dir/watch.out")"
  start=$(clock_ms)
  if ! wait_poll_cycle "$state" "$watcher"; then
    elapsed=$(($(clock_ms) - start))
    [ ! -e "$dir/operation-returned" ] || fail "$mode: operation ended without a completed watcher poll"
    fail "$mode: watcher poll still incomplete after $elapsed ms with the operation active: $(cat "$dir/watch.out")"
  fi
  elapsed=$(($(clock_ms) - start))
  printf '%s: dispatch poll %s ms\n' "$mode" "$elapsed"
  [ ! -e "$dir/operation-returned" ] || fail "$mode: the watcher waited for the slow operation"
  reap "$watcher"; watcher=
  start_watch
  wait_poll_cycle "$state" "$watcher" || fail "$mode: replacement watcher did not finish its poll"
  [ ! -e "$dir/operation-returned" ] || fail "$mode: original operation ended before the replacement poll"
  [ "$(wc -l < "$dir/attempts")" -eq 1 ] || fail "$mode: replacement watcher duplicated the in-flight operation"
  touch "$release"
  case "$mode" in
    send) result="$state/.pause-notice-parked"; pattern='^pending:100$' ;;
    retry) result="$state/owned-waits/resume/parked"; pattern='specific launch refusal' ;;
    general) result="$state/.pause-resume-failed-parked"; pattern='^$' ;;
  esac
  for _ in {1..100}; do
    if [ "$mode" = general ]; then
      [ ! -f "$result" ] || break
    elif grep -Eq "$pattern" "$result" 2>/dev/null; then
      break
    fi
    sleep 0.1
  done
  if [ "$mode" = general ]; then
    [ -f "$result" ] || fail 'general pause failure was lost across watcher restart'
  else
    grep -Eq "$pattern" "$result" || fail "$mode: failure was lost across watcher restart"
  fi
  start=$(clock_ms)
  wait_poll_cycle "$state" "$watcher" || fail "$mode: watcher did not finish its observation poll"
  elapsed=$(($(clock_ms) - start))
  printf '%s: observation poll %s ms\n' "$mode" "$elapsed"
  [ "$(wc -l < "$dir/attempts")" -eq 1 ] || fail "$mode: retry ignored its grace period"
  [ "$mode" = general ] || [ -f "$state/owned-waits/resume/parked" ] || fail "$mode: wait evidence was lost"
  touch "$dir/permit"
  if [ "$mode" = general ]; then
    touch -t 202001010000 "$result"
  else
    touch -t 202001010000 "$state/.pause-notice-parked"
  fi
  for _ in {1..300}; do
    if [ ! -f "$state/parked.parked" ] && { [ "$mode" = send ] || [ ! -e "$result" ]; }; then break; fi
    sleep 0.1
  done
  [ ! -f "$state/parked.parked" ] || fail "$mode: expired retry did not resume the worker"
  [ "$mode" = send ] || [ ! -e "$result" ] || fail "$mode: success did not clear the failed retry receipt"
  pass "$mode: slow pause resumption allowed the watcher and its replacement to finish polls"
)

test_slow_pause_resume_dispatch() {
  test_slow_pause_resume_keeps_polling send || return 1
  test_slow_pause_resume_keeps_polling retry || return 1
  test_slow_pause_resume_keeps_polling general
}

# A paused: line naming when the wait clears is rechecked at that time when it
# falls within the flat cadence, but a distant or mistyped time cannot extend
# the cadence, and a time that has passed is rechecked at once.
paused_until_fixture() {  # <name> <until-epoch> <status-age-secs>
  local name=$1 until=$2 age=$3 dir state statusf window key back
  dir=$(make_case "$name"); state="$dir/state"
  window="test:fm-until"
  statusf="$state/until.status"
  printf 'idle, waiting for the reset\n' > "$dir/pane.txt"
  printf 'window=%s\nkind=secondmate\n' "$window" > "$state/until.meta"
  printf 'paused: rate limit resets, until %s, then resuming\n' "$(iso_utc_at "$until")" > "$statusf"
  back=$(( $(date +%s) - age ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-until_status"
  key=$(printf '%s' "$window" | tr '.:/' '___')
  printf '%s' "$(hash_text 'idle, waiting for the reset')" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s\n' "$dir"
}

until_watch() {  # <dir> <cadence> -> pid in UNTIL_PID
  local dir=$1
  PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW=test:fm-until FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available' \
    FM_STATE_OVERRIDE="$dir/state" FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
    FM_PAUSE_RESURFACE_SECS="$2" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$dir/watch.out" 2>&1 &
  UNTIL_PID=$!
}

test_paused_until_near_future_is_quiet_before_the_cadence() {
  local dir state
  dir=$(paused_until_fixture until-near-future "$(( $(date +%s) + 120 ))" 60); state="$dir/state"
  until_watch "$dir" 240
  if ! wait_poll_cycle "$state" "$UNTIL_PID" || ! wait_poll_cycle "$state" "$UNTIL_PID"; then
    reap "$UNTIL_PID"; fail "a declared wait with a near-future until time was rechecked before that time: $(cat "$dir/watch.out")"
  fi
  [ ! -s "$state/.wake-queue" ] || fail "a declared wait with a near-future until time was queued for a recheck"
  reap "$UNTIL_PID"
  pass "a declared wait naming a near-future until time stays quiet until that time"
}





# --- a live worker paused on its own background job --------------------------
# An older free-text job pause cannot identify its process, so the watcher asks
# the worker to recheck it once. A deadline remains an explicit condition.
bg_job_paused_case() {  # <name> <status-line> -> dir
  local dir state window key
  dir=$(make_case "$1"); state="$dir/state"; window="test:fm-parked"
  mkdir -p "$dir/data" "$dir/config"
  fm_test_tasks_toml "$dir/.tasks.toml" || return 1
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$dir/data/backlog.md"
  printf 'window=%s\nkind=scout\nharness=claude\nbackend=tmux\n' "$window" > "$state/parked.meta"
  printf '%s\n' "$2" > "$state/parked.status"
  printf '%s' "$(seen_sig "$state/parked.status")" > "$state/.seen-parked_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  printf 'nightly build running' > "$dir/pane.txt"
  printf '%s' "$(hash_text 'nightly build running')" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s\n' "$dir"
}

bg_job_stale_wakes() {  # <state> -> count of stale wakes queued for the parked window
  awk -F '\t' '$3 == "stale" && $4 == "test:fm-parked" { n++ } END { print n + 0 }' \
    "$1/.wake-queue" 2>/dev/null || echo 0
}

test_paused_bg_job_without_reference_is_rechecked_once() {
  local dir state FM_HOME FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE
  dir=$(bg_job_paused_case bg-job-no-until \
    "paused [key=nightly-build] [at=$(( $(date +%s) - 120 ))]: nightly build; resume when the job finishes")
  state="$dir/state"
  export FM_HOME="$dir" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config"
  parked_watch_round "$state" "$dir/fakebin" "$dir/watch.out" "$dir/pane.txt" test:fm-parked absorb \
    || fail "legacy job recheck unexpectedly woke the primary"
  [ -f "$state/parked.inbox/001.msg" ] || fail "legacy job wait was not rechecked"
  mv "$state/parked.inbox/001.msg" "$state/parked.inbox/handled/"
  printf '[bg failed] nightly build - Exited with code 1' > "$dir/pane.txt"
  parked_watch_round "$state" "$dir/fakebin" "$dir/watch.out" "$dir/pane.txt" test:fm-parked absorb \
    || fail "the legacy recheck repeated"
  [ ! -f "$state/parked.inbox/002.msg" ] || fail "legacy job recheck was duplicated"
  [ "$(bg_job_stale_wakes "$state")" -eq 0 ] \
    || fail "legacy job recheck also queued a primary stale wake"
  pass "a legacy job pause is rechecked once without waking the primary"
}

test_expired_pause_reaches_busy_worker() {
  local dir state gen variant FM_HOME FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE
  for variant in busy load; do
    dir=$(bg_job_paused_case "expired-$variant" "paused [at=100]: until 2000-01-01T00:00Z load1 < 99999 waiting for capacity")
    state="$dir/state"
    cat > "$dir/fakebin/uptime" <<'SH'
#!/usr/bin/env bash
printf 'load average: 999999.00, 999999.00, 999999.00\n'
SH
    chmod +x "$dir/fakebin/uptime"
    if [ "$variant" = busy ]; then
      gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" parked)
      printf 'busy_gen=%s\n' "$gen" >> "$state/parked.meta"
      "$ROOT/bin/fm-busy-event.sh" apply "$state" parked busy --gen "$gen" --source claude-hook --event prompt
    fi
    export FM_HOME="$dir" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config"
    parked_watch_round "$state" "$dir/fakebin" "$dir/watch.out" "$dir/pane.txt" test:fm-parked absorb \
      || fail "$variant: expired pause scan unexpectedly woke the primary"
    [ -f "$state/parked.inbox/001.msg" ] || fail "$variant: expired pause did not reach worker"
  done
  pass 'an expired pause reaches a busy worker or one waiting on high load'
}

test_parked_resume_capacity_denial_is_bounded() {
  local dir state
  dir=$(make_case resume-failures); state="$dir/state"
  mkdir -p "$dir/scripts" "$dir/config"
  cat > "$dir/scripts/fm-control.sh" <<'SH'
#!/usr/bin/env bash
cat "$FM_STATE_OVERRIDE/capacity-reason"
exit 75
SH
  chmod +x "$dir/scripts/fm-control.sh"
  printf 'kind=scout\n' > "$state/parked.meta"
  printf 'paused [at=100]: until 2000-01-01T00:00Z\n' > "$state/parked.status"
  printf 'park_phase=parked\n' > "$state/parked.parked"
  printf '100' > "$state/.pause-notice-parked"
  printf 'defer memory kept for the owner\n' > "$state/capacity-reason"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/config" FM_OWNED_WAIT_SECS=0 \
    bash -c '
      . "$1"
      SCRIPT_DIR="$2/scripts"
      pause_backlog_hold() { return 1; }
      fm_task_inbox_grace_secs() { printf 0; }
      wake() { :; }
      for i in 1 2 3; do
        paused_until_resume test:fm-parked parked "paused [at=100]: until 2000-01-01T00:00Z" || exit 1
        wait "$!" || exit 1
        owned_wait_pages || exit 1
        if [ "$i" = 2 ]; then
          [ "$(wc -l < "$FM_WAKE_QUEUE")" -eq 1 ] || exit 2
          printf "defer governor sample unavailable\n" > "$STATE/capacity-reason"
        fi
      done
    ' _ "$ROOT/bin/fm-watch.sh" "$dir" || fail 'resume retries did not complete'
  [ "$(wc -l < "$state/.wake-queue")" -eq 2 ] || fail 'resume did not page exactly once per cause'
  grep -F 'FIRSTMATE FAULT' "$state/.wake-queue" | grep -Fq 'defer memory kept for the owner' ||
    fail 'the original capacity verdict was lost'
  grep -F 'FIRSTMATE FAULT' "$state/.wake-queue" | grep -Fq 'defer governor sample unavailable' ||
    fail 'the changed capacity verdict was lost'
  [ ! -f "$state/.obligation-pause-parked" ] || fail 'the retry also left a recurring obligation'
  pass 'capacity-blocked timed resumption pages once for each cause without a recurring obligation'
}

test_resume_and_dispatch_capacity_actions() (
  local dir state cause
  dir=$(make_case capacity-actions); state="$dir/state"
  mkdir -p "$dir/config" "$dir/units" "$dir/locks"
  printf 'spawn_gen=one\npark_phase=parked\n' > "$state/resuming.parked"
  export FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/config"
  export FM_OWNED_WAIT_SECS=0 FM_GOVERNOR_DIR="$dir/units" FM_TEST_LOCK_DIR="$dir/locks"
  # A new watcher reads the durable receipts on every pass. No notification
  # leaves this disposable home.
  sample() {
    bash -c '
      . "$1"
      captain_fault_notice() { :; }
      diagnostic="deferred: machine: $2; task resuming stays parked and will be retried"
      if [ -n "$3" ]; then
        diagnostic="$diagnostic"$'"'"'\n'"'"'"deferred: resuming will resume when capacity is available; response saved at $STATE/resuming.inbox/001.msg"
      fi
      # A previously installed watcher did not record the controller exit status.
      resume_wait_observe resuming 100 "$diagnostic" || exit 1
      printf "pending\tmachine: %s\n" "$2" | owned_wait dispatch || exit 1
      owned_wait_pages || exit 1
    ' _ "$ROOT/bin/fm-watch.sh" "$1" "${2:-}" || fail 'capacity action probe failed'
  }
  sample 'high contention' legacy-send
  for cause in 'critical contention' 'CPU budget in use'; do sample "$cause"; done
  [ "$(wc -l < "$state/.wake-queue")" -eq 2 ] ||
    fail "a single capacity action woke the primary repeatedly: $(cat "$state/.wake-queue")"
  if ! grep -Fq 'CPU budget in use' "$state/owned-waits/resume/resuming" ||
    ! grep -Fq 'CPU budget in use' "$state/owned-waits/dispatch/pending"; then
    fail 'the latest admission verdict was lost'
  fi
  sample 'critical memory contention'
  [ "$(wc -l < "$state/.wake-queue")" -eq 4 ] || fail 'a distinct memory shortage was silenced'
  sample 'queued behind earlier'
  sample 'queued behind promoted'
  [ "$(wc -l < "$state/.wake-queue")" -eq 6 ] || fail 'a changed queue head repeated the same action'
  printf 'spawn_gen=two\npark_phase=parked\n' > "$state/resuming.parked"
  sample 'queued behind promoted'
  [ "$(wc -l < "$state/.wake-queue")" -eq 7 ] || fail 'a fresh generation inherited the old notification'
  sample 'governor sample unavailable'
  [ "$(wc -l < "$state/.wake-queue")" -eq 9 ] || fail 'a real probe failure did not reach the primary'
  python3 -B - "$ROOT/bin" <<'PY' || fail 'capacity grouping hid a different refusal'
import sys
sys.path.insert(0, sys.argv[1])
from fm_owned_wait import capacity_action

def action(kind, text):
    return capacity_action(kind, "pending", dict(cause=text, identity="generation:one", since=1))

prefix = "deferred: lane capacity of this home (test) does not admit another lane: "
assert action("dispatch", prefix + "machine: high contention") == action("dispatch", "machine: CPU budget in use")
assert action("dispatch", prefix + "machine: high contention; disk: low") is None
assert action("dispatch", "machine: queued behind x; store unreadable") is None
assert action("resume", "deferred: machine: high contention; task another stays parked and will be retried") is None
assert action("resume", "deferred: machine: critical memory contention; task pending stays parked and will be retried") is None
PY
  pass 'resume and dispatch retain live capacity readings and page once per action across watcher restarts'
)

test_parked_capacity_send_and_retry_share_one_notice() (
  local dir state
  dir=$(make_case capacity-send-retry)
  state="$dir/state"
  mkdir -p "$dir/scripts" "$dir/config" "$state/parked.inbox"
  cat > "$dir/scripts/fm-control.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_HOME/attempts"
cat "$FM_HOME/resume-output" >&2
exit "$(cat "$FM_HOME/resume-exit")"
SH
  cat > "$dir/scripts/fm-send.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$2" > "$FM_STATE_OVERRIDE/$1.inbox/001.msg"
"$(dirname "$0")/fm-control.sh" "$1" resume || rc=$?
printf 'deferred: %s will resume when capacity is available; response saved at %s\n' "$1" "$FM_STATE_OVERRIDE/$1.inbox/001.msg" >&2
exit "${rc:-0}"
SH
  chmod +x "$dir/scripts/fm-control.sh" "$dir/scripts/fm-send.sh"
  printf 'kind=scout\nspawn_gen=one\n' > "$state/parked.meta"
  printf 'spawn_gen=one\npark_phase=parked\n' > "$state/parked.parked"
  printf 'paused [at=100]: until 2000-01-01T00:00Z\n' > "$state/parked.status"
  printf '75\n' > "$dir/resume-exit"
  export FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/config" FM_OWNED_WAIT_SECS=0
  run_attempt() {
    bash -c '
      . "$1"
      SCRIPT_DIR="$FM_HOME/scripts"
      pause_backlog_hold() { return 1; }
      fm_task_inbox_grace_secs() { printf 0; }
      wake() { :; }
      paused_until_resume test:fm-parked parked "paused [at=100]: until 2000-01-01T00:00Z" || exit 1
      wait "$!" || exit 1
      owned_wait_pages
    ' _ "$ROOT/bin/fm-watch.sh"
  }
  printf 'deferred: machine: memory kept for the owner; task parked stays parked and will be retried\n' > "$dir/resume-output"
  run_attempt || fail 'the first expired wait did not hand off its resume'
  run_attempt || fail 'the replacement watcher did not retry the resume'
  run_attempt || fail 'the second retry failed to record the wait'
  assert_equals 1 "$(wc -l < "$state/.wake-queue" | tr -d ' ')" 'the same denial must not page again after the inbox handoff'
  grep -Fq 'resume capacity wait for parked' "$state/.wake-queue" || fail 'normal admission should be identified as capacity'
  ! grep -Fq 'FIRSTMATE FAULT' "$state/.wake-queue" || fail 'normal admission was labeled as a fault'
  assert_equals 3 "$(wc -l < "$dir/attempts" | tr -d ' ')" 'the watcher must continue retrying'
  [ -s "$state/parked.inbox/001.msg" ] || fail 'the pending work was lost'
  [ ! -e "$state/parked.inbox/002.msg" ] || fail 'the watcher enqueued a duplicate resume'
  printf 'deferred: machine: critical memory contention; task parked stays parked and will be retried\n' > "$dir/resume-output"
  run_attempt || fail 'the changed capacity cause was not observed'
  grep -F 'resume capacity wait for parked' "$state/.wake-queue" | grep -Fq 'critical memory contention' ||
    fail 'the changed capacity cause did not reach the primary'
  printf '1\n' > "$dir/resume-exit"
  printf 'error: the replacement agent for parked could not be launched on codex\n' >> "$dir/resume-output"
  run_attempt || fail 'the actual launch failure was not observed'
  grep -F 'FIRSTMATE FAULT' "$state/.wake-queue" | grep -Fq 'the replacement agent for parked could not be launched on codex' ||
    fail 'the capacity diagnostic hid a genuine launch failure'
  assert_equals 3 "$(wc -l < "$state/.wake-queue" | tr -d ' ')" 'only the first deferral, changed cause, and launch failure should page'
  pass 'a durable resume deferral survives the inbox handoff and watcher replacement without a duplicate wake'
)

test_parked_resume_deferral_uses_cause_age() (
  local dir state
  dir=$(make_case resume-cause-age)
  state="$dir/state"
  mkdir -p "$dir/config" "$dir/units" "$dir/locks"
  export FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/config"
  export FM_OWNED_WAIT_SECS=900 FM_GOVERNOR_DIR="$dir/units" FM_TEST_LOCK_DIR="$dir/locks"
  bash -s "$ROOT/bin/fm-watch.sh" <<'SH' || fail 'a parked resume used the wrong notification clock'
  . "$1"
  set -e
  for task in paused presentation oldest newer protected broken; do
    printf 'spawn_gen=one\npark_phase=parked\n' > "$STATE/$task.parked"
  done
  # The due wait has lasted hours. Its current cause was just observed.
  resume_wait_observe paused key 'deferred: general pause covers task paused' --exit-status 75
  resume_wait_observe protected key 'deferred: task protected waits for a fresh Codex weekly balance above the floor' --exit-status 75
  resume_wait_observe presentation key 'deferred: Herdr presentation lock busy; presentation stays parked pending retry' --exit-status 75
  resume_wait_observe oldest key 'deferred: machine: desktop CPU budget in use; task oldest stays parked and will be retried' --exit-status 75
  resume_wait_observe newer key "deferred: machine: desktop CPU budget in use; task newer stays parked and will be retried
deferred: newer will resume when capacity is available; response saved at $STATE/newer.inbox/001.msg"
  resume_wait_observe broken key 'deferred: machine: desktop CPU budget in use; task broken stays parked and will be retried' --exit-status 1
  age_records() {
    python3 -B - "$STATE/owned-waits/resume" "$1" <<'PY'
import json, sys, time
from pathlib import Path

now = time.time()
for path in Path(sys.argv[1]).iterdir():
    row = json.loads(path.read_text())
    row['since'] = now - (7200 if path.name == 'oldest' else 3600)
    row['cause_since'] = now - int(sys.argv[2])
    path.write_text(json.dumps(row))
PY
  }
  age_records 15
  owned_wait_pages
  [ "$(wc -l < "$FM_WAKE_QUEUE")" -eq 1 ]
  grep -F 'FIRSTMATE FAULT' "$FM_WAKE_QUEUE" | grep -Fq 'resume wait for broken'
  age_records 905
  # The direct retry replaces a legacy delivery receipt without restarting
  # the cause clock. Both CPU refusals should produce one host notice.
  resume_wait_observe newer key 'deferred: machine: desktop CPU budget in use; task newer stays parked and will be retried' --exit-status 75
  owned_wait_pages
  [ "$(wc -l < "$FM_WAKE_QUEUE")" -eq 5 ]
  grep -Fq 'resume capacity wait for protected' "$FM_WAKE_QUEUE"
  grep -F 'resume capacity wait for oldest' "$FM_WAKE_QUEUE" | grep -Fq '1 more parked worker'
  grep -Fq 'resume capacity wait for presentation' "$FM_WAKE_QUEUE"
  grep -Fq 'resume capacity wait for paused' "$FM_WAKE_QUEUE"
  owned_wait_pages
  [ "$(wc -l < "$FM_WAKE_QUEUE")" -eq 5 ]
  resume_wait_observe oldest key 'error: the replacement agent for oldest could not be launched on codex' --exit-status 1
  owned_wait_pages
  grep -F 'FIRSTMATE FAULT' "$FM_WAKE_QUEUE" | grep -Fq 'the replacement agent for oldest could not be launched'
SH
  pass 'only a sustained deferral uses the cause deadline and launch failures still page promptly'
)

test_unfinished_resume_episode() (
  local dir state record
  dir=$(make_case interrupted-resume)
  state="$dir/state"
  mkdir -p "$dir/scripts" "$dir/config" "$dir/work"
  cat > "$dir/scripts/fm-control.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' 'backlog still held during resume' >&2
exit 75
SH
  chmod +x "$dir/scripts/fm-control.sh"
  printf 'kind=ship\nspawn_gen=attempt-1\nwindow=test:fm-waiter\nworktree=%s\n' "$dir/work" > "$state/waiter.meta"
  cp "$state/waiter.meta" "$state/waiter.parked"
  printf 'park_phase=stopping\npark_wait=paused [at=100]: until 2000-01-01T00:00Z\n' >> "$state/waiter.parked"
  printf 'paused [at=100]: until 2000-01-01T00:00Z\n' > "$state/waiter.status"
  printf '100' > "$state/.pause-notice-waiter"
  cp "$state/waiter.parked" "$dir/saved"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/config" FM_OWNED_WAIT_SECS=0 \
    bash -c '
      . "$1"
      SCRIPT_DIR="$2/scripts"
      pause_backlog_hold() { CAPTAIN_HOLD_IDS=""; return 0; }
      fm_task_inbox_grace_secs() { printf 0; }
      for _ in 1 2; do
        paused_until_resume test:fm-waiter waiter "$(cat "$STATE/waiter.status")" || exit 1
        wait "$!" || exit 1
        owned_wait_pages || exit 1
      done
    ' _ "$ROOT/bin/fm-watch.sh" "$dir" || fail 'resume retry did not finish'
  record="$state/owned-waits/resume/waiter"
  grep -Fq 'backlog still held during resume' "$record" || fail 'did not retain the concrete refusal'
  grep -Fq 'backlog still held during resume' "$state/.wake-queue" || fail 'an interrupted park hid the overdue resume'
  [ "$(grep -c 'firstmate-fault:resume:' "$state/.wake-queue")" = 1 ] || fail 'duplicate resume alarm'
  cmp -s "$dir/saved" "$state/waiter.parked" || fail 'the deadline changed the park receipt'
  # A fresh controller must neither repeat the page nor carry it to a new launch.
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/config" FM_OWNED_WAIT_SECS=0 \
    bash -c '
      . "$1"
      owned_wait_pages || exit 1
      printf "kind=ship\nspawn_gen=attempt-2\nwindow=test:fm-waiter\nworktree=%s\n" "$2/work" > "$STATE/waiter.meta"
      resume_wait_observe waiter 100 "later refusal from the old launch" || exit 1
      owned_wait_pages || exit 1
    ' _ "$ROOT/bin/fm-watch.sh" "$dir" || fail 'could not inspect the replacement owner'
  [ "$(grep -c 'firstmate-fault:resume:' "$state/.wake-queue")" = 1 ] || fail 'old park followed a new worker'
  pass 'a verified interrupted park keeps its resume deadline and alerts once without overriding a hold'
)

test_timed_resume_delivers_pending_notice() (
  local dir state
  dir=$(make_case retry-delivery)
  state="$dir/state"
  mkdir -p "$dir/scripts" "$dir/config" "$dir/work" "$dir/project"
  cat > "$dir/scripts/fm-control.sh" <<'CONTROL'
#!/usr/bin/env bash
set -eu
id=$1
[ "$2" = resume ]
if [ "$id" = refused ]; then
  echo 'wait for capacity' >&2
  exit 75
fi
printf 'kind=ship\nharness=codex\nbackend=tmux\nwindow=new:fm-%s\nendpoint_task_id=%s\nspawn_gen=new\nproject=%s/project\nworktree=%s/work\n' \
  "$id" "$id" "$FM_HOME" "$FM_HOME" > "$FM_STATE_OVERRIDE/$id.meta"
rm "$FM_STATE_OVERRIDE/$id.parked"
case "$id" in
  resolved) printf 'resolved [key=check]: handled\n' >> "$FM_STATE_OVERRIDE/$id.status" ;;
  acknowledged) mv "$FM_STATE_OVERRIDE/$id.inbox/001.msg" "$FM_STATE_OVERRIDE/$id.inbox/handled/" ;;
  replaced) printf 'endpoint_task_id=another\n' >> "$FM_STATE_OVERRIDE/$id.meta" ;;
esac
CONTROL
  chmod +x "$dir/scripts/fm-control.sh"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/config" FM_TASK_INBOX_GRACE_SECS=90 \
    bash -s -- "$ROOT/bin/fm-watch.sh" "$dir" <<'RETRY' || fail 'pending notice failed its exact resume handoff'
. "$1"
SCRIPT_DIR="$2/scripts"
declared='paused [key=check] [at=100]: waiting for validation [wait-job=check]'
pause_backlog_hold() {
  case "$1" in
    held) CAPTAIN_HOLD_IDS=held; return 0 ;;
    unreadable) return 2 ;;
    *) return 1 ;;
  esac
}
fm_backend_agent_state() { if [ "$2" = new:fm-absent ]; then echo missing; else echo alive; fi; }
fm_backend_composer_state() { if [ "$2" = new:fm-composing ]; then echo pending; else echo empty; fi; }
fm_backend_send_text_submit() {
  [ "$1" = tmux ] && [ "$2" = new:fm-ready ] && [ "$7" = fm-ready ] || { echo unsafe >> "$STATE/submits"; return 1; }
  printf '%s\t%s\n' "$2" "$3" >> "$STATE/submits"
  printf 'empty\n'
}
fm_busy_classify_meta() {
  case "$2" in
    busy) echo 'busy codex-rollout' ;;
    loading) echo 'unknown codex-rollout' ;;
    *) echo 'idle codex-rollout' ;;
  esac
}
watcher_capture() { WATCHER_CAPTURE=''; }
for id in refused composing busy absent loading replaced acknowledged resolved held unreadable ready; do
  printf 'spawn_gen=old\nwindow=old:fm-%s\nkind=ship\n' "$id" > "$STATE/$id.meta"
  printf 'park_phase=stopping\nspawn_gen=old\npark_phase=parked\n' > "$STATE/$id.parked"
  printf '%s\n' "$declared" > "$STATE/$id.status"
  printf '100' > "$STATE/.pause-notice-$id"
  notice=$(fm_task_inbox_write "$STATE" "$id" "Your declared pause condition has been reached. Pause: $declared") || exit 1
  touch -t 200001010000 "$notice" "$STATE/.pause-notice-$id" || exit 1
  pause_timed_delivery "$id" "old:fm-$id" "$declared" 100 100 'condition ready' 0 '' || exit 1
  [ "$id" = acknowledged ] || [ -f "$notice" ] || exit 2
  [ ! -e "$STATE/$id.inbox/002.msg" ] || exit 3
done
[ -e "$STATE/refused.parked" ] && [ -f "$STATE/acknowledged.inbox/handled/001.msg" ] || exit 4
[ -s "$STATE/submits" ] || { echo 'no handoff to the new idle endpoint' >&2; exit 5; }
inbox_steer_check new:fm-ready ready || exit 6
[ "$(wc -l < "$STATE/submits")" -eq 1 ] || { cat "$STATE/submits"; exit 7; }
grep -Fq 'new:fm-ready' "$STATE/submits" && grep -Fq 'Firstmate instruction waiting' "$STATE/submits" || exit 8
RETRY
  pass 'after a deferred resume only a verified idle successor receives the original pending notice once'
)

test_resume_owned_waits() {
  test_parked_resume_capacity_denial_is_bounded
  test_resume_and_dispatch_capacity_actions
  test_parked_capacity_send_and_retry_share_one_notice
  test_parked_resume_deferral_uses_cause_age
  test_unfinished_resume_episode
  test_timed_resume_delivers_pending_notice
}

test_worker_idle_episode_survives_reminders() {
  local dir state
  dir=$(make_case idle-episode); state="$dir/state"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    marker="$STATE/.worker-idle-task"
    meta="$STATE/task.meta"
    printf "spawn_gen=g1\nwindow=test:task\n" > "$meta"
    touch -t 200001010000 "$marker"
    legacy=$(stat_mtime "$marker") || exit 1
    worker_idle_record "$marker" "$meta" 1800000000 || exit 2
    [ "$(stat_mtime "$marker")" = "$legacy" ] || exit 3
    touch "$marker"
    worker_idle_record "$marker" "$meta" 1800000001 || exit 4
    grep -Fxq "$legacy"$'"'"'\t'"'"'g1$'"'"'\t'"'"'test:task "$marker" || exit 5
    printf "spawn_gen=g2\nwindow=test:task\n" > "$meta"
    worker_idle_record "$marker" "$meta" 1800000002 || exit 6
    grep -Fxq 1800000002$'"'"'\t'"'"'g2$'"'"'\t'"'"'test:task "$marker"
  ' _ "$WATCH" || fail 'an idle reminder or relaunch corrupted the idle episode'
  pass 'idle episode survives reminders and resets for a new launch'
}

test_codex_provider_failure_wakes_without_an_idle_or_status_record() {
  local dir state
  dir=$(make_case codex-provider-failure)
  state="$dir/state"
  printf 'kind=scout\nbackend=tmux\nharness=codex\nwindow=test:fm-probe\nbusy_gen=g1\n' > "$state/probe.meta"
  printf 'g1\n' > "$state/probe.busy-gen"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/config" \
    bash -c '
      . "$1"
      fm_busy_classify_meta() {
        printf "unknown codex-runtime"
        if [ "${5:-}" = observe ]; then
          printf "\tg1:thread:%s\tcyber_policy\tProvider rejected the request" "$turn"
        fi
      }
      wake() { :; }
      turn=t1
      worker_completion_tick && worker_completion_tick || exit 1
      [ ! -e "$STATE/.worker-idle-probe" ] && [ ! -e "$STATE/probe.status" ] || exit 2
      [ "$(grep -c "cyber_policy.*Provider rejected the request" "$STATE/.wake-queue")" = 1 ] || exit 3
      printf "paused: [wait-job=build] the current build is running\n" > "$STATE/probe.status"
      turn=t2
      worker_completion_tick || exit 4
      [ "$(grep -c "cyber_policy.*Provider rejected the request" "$STATE/.wake-queue")" = 2 ] || exit 5
      [ -f "$STATE/.obligation-park-probe" ] || exit 6
      rm -f -- "$STATE/.obligation-park-probe"
      worker_report_turn_failure() { return 1; }
      turn=t3
      worker_completion_tick || exit 7
      [ -f "$STATE/.obligation-park-probe" ] && [ ! -e "$STATE/probe.parked" ]
    ' _ "$WATCH" || fail 'Codex provider failure did not reach the queue independently of idle and wait review'
  pass 'Codex provider errors wake once per turn without replacing declared waits or implying idle'
}

test_parked_resolution_needs_an_owner() (
  local dir state
  dir=$(make_case parked-resolution-owner)
  state="$dir/state"
  mkdir -p "$dir/data" "$dir/config" "$state/probe.inbox"
  printf 'kind=scout\nbackend=tmux\nspawn_gen=launch1\n' >"$state/probe.meta"
  printf 'resolved [at=1000]: one comparison finished\n' >"$state/probe.status"
  printf 'park_phase=parked\nspawn_gen=launch1\npark_wait=resolved [at=1000]: one comparison finished\n' >"$state/probe.parked"
  cat > "$dir/check.sh" <<'SH'
. "$1"
WORKER_COMPLETION_OWNER=$$
WORKER_COMPLETION_OWNER_IDENTITY=
worker_completion_owner_current() { :; }
fm_backlog_meta_spawn_gen_optional() { FM_BACKLOG_META_SPAWN_GEN=launch1; }
worker_review_herdr_pane() { :; }
pause_backlog_hold() { return 1; }
worker_completion_tick
SH
  observe_park() {
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/config" FM_DATA_OVERRIDE="$dir/data" \
      bash "$dir/check.sh" "$WATCH" || fail 'parked-worker recovery pass failed'
  }
  printf '1000\nHold new work\n' >"$state/.pause-general"
  printf 'park_cause=general-pause\npark_pause_epoch=1000\npark_jobs_stopped_epoch=1000\n' >>"$state/probe.parked"
  observe_park
  [ ! -e "$state/primary-actions/probe/review-park-launch1" ] || fail 'a deliberate pause requested recovery'
  rm -f -- "$state/.pause-general"
  printf 'park_cause=\n' >>"$state/probe.parked"
  observe_park
  [ -s "$state/primary-actions/probe/review-park-launch1" ] || fail 'the parked resolution has no next owner'
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data" \
    bash "$ROOT/bin/fm-primary-action.sh" resolve probe review-park-launch1 --evidence 'Duty recorded' || fail 'review could not settle'
  touch "$state/probe.inbox/001.msg"
  observe_park
  [ ! -e "$state/primary-actions/probe/review-park-launch1" ] || fail 'a settled review was reopened'
  [ "$(grep -c 'primary-action:probe:review-park-launch1' "$state/.wake-queue")" -eq 1 ] ||
    fail 'the same parked launch asked for review twice'
  [ -f "$state/probe.parked" ] && [ -f "$state/probe.meta" ] || fail 'review resumed the worker without authority'
  printf 'spawn_gen=launch2\n' >>"$state/probe.meta"
  printf 'spawn_gen=launch2\npark_cause=reviewed-idle\n' >>"$state/probe.parked"
  sed 's/GEN=launch1/GEN=launch2/' "$dir/check.sh" >"$dir/next.sh"
  mv "$dir/next.sh" "$dir/check.sh"
  observe_park
  [ ! -e "$state/primary-actions/probe/review-park-launch2" ] || fail 'a reviewed idle worker was reported as unowned'
  pass 'a resolved step parked without a wait receives one primary action for its launch'
)

test_parked_action_reused_after_resolution() (
  local dir state actions wait review
  dir=$(make_case parked-old-action)
  state="$dir/state"
  actions="$state/primary-actions/probe"
  mkdir -p "$dir/data" "$dir/config" "$actions" "$state/probe.inbox"
  wait='paused [key=result] [at=2000]: waiting for the match [wait-action=match]'
  review='review-stale-action-2000'
  printf 'kind=ship\nbackend=tmux\nspawn_gen=launch1\n' > "$state/probe.meta"
  printf '%s\n' "$wait" > "$state/probe.status"
  printf 'park_phase=parked\nspawn_gen=launch1\npark_wait=%s\n' "$wait" > "$state/probe.parked"
  cat > "$dir/check.sh" <<'SH'
. "$1"
pause_backlog_hold() { return 1; }
pause_operation_start() { echo called >> "$FM_HOME/resumes"; }
paused_until_resume w1 probe "$2"
SH
  scan_action() {
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/config" FM_DATA_OVERRIDE="$dir/data" \
      bash "$dir/check.sh" "$WATCH" "$wait" || fail 'action wait scan failed'
  }
  printf '1800\tassigned-worker\tresult pending\n' > "$actions/.settled-match"
  scan_action
  printf '1900\tresolved\tverified evidence\n' > "$actions/.settled-match"
  printf 'live action\n' > "$actions/match"
  scan_action
  rm -f -- "$actions/match"
  printf '1000\nHold new work\n' > "$state/.pause-general"
  scan_action
  rm -f -- "$state/.pause-general"
  printf 'spawn_gen=launch2\n' >> "$state/probe.meta"
  scan_action
  [ ! -e "$actions/$review" ] && [ ! -e "$dir/resumes" ] || fail 'a live, held or superseded wait triggered recovery'
  printf 'spawn_gen=launch2\n' >> "$state/probe.parked"
  scan_action
  [ -s "$actions/$review" ] || fail 'a newer parked wait on an already closed action lost its owner'
  assert_contains "$(cat "$actions/$review")" 'match' 'the primary cannot identify the earlier action'
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data" \
    bash "$ROOT/bin/fm-primary-action.sh" resolve probe "$review" --evidence 'Delivered the prior result' ||
    fail 'cannot resolve the new review'
  scan_action
  [ ! -e "$actions/$review" ] && [ ! -e "$dir/resumes" ] || fail 'old evidence resumed a worker or reopened a settled review'
  [ "$(grep -c "primary-action:probe:$review" "$state/.wake-queue")" -eq 1 ] || fail 'duplicate stale action notice'
  printf '2001\tresolved\tnew evidence\n' > "$actions/.settled-match"
  scan_action
  [ -s "$dir/resumes" ] || fail 'a later resolution did not take the normal delivery path'
  # A subsequent wait names a different prerequisite without ever opening
  # it. The previous receipt is unrelated and cannot release this worker.
  wait='paused [key=limit] [at=2010]: waiting for a decision [wait-action=platform]'
  review='review-stale-action-2010'
  printf '%s\n' "$wait" >> "$state/probe.status"
  printf 'park_wait=%s\n' "$wait" >> "$state/probe.parked"
  mkdir "$state/.primary-action-probe-platform.lock"
  printf '%s\n' "$$" > "$state/.primary-action-probe-platform.lock/pid"
  scan_action
  [ ! -e "$actions/$review" ] || fail 'a writer publishing its action was treated as absent'
  rm -f -- "$state/.primary-action-probe-platform.lock/pid"
  rmdir "$state/.primary-action-probe-platform.lock"
  scan_action
  scan_action
  [ -s "$actions/$review" ] || fail 'a parked action with no registered owner disappeared from supervision'
  assert_contains "$(cat "$actions/$review")" 'platform' 'the missing action was not identified'
  [ ! -e "$actions/platform" ] && [ ! -e "$actions/.settled-platform" ] || fail 'recovery invented an action or a result'
  [ "$(wc -l < "$dir/resumes")" -eq 1 ] || fail 'an unregistered action caused an automatic resume'
  [ "$(grep -c "primary-action:probe:$review" "$state/.wake-queue")" -eq 1 ] || fail 'an unregistered action caused repeat notices'
  pass 'a parked wait without a current action gets one review without reusing or fabricating a receipt'
)

test_completion_rotation_survives_owner_turnover() {
  local dir state
  dir=$(make_case completion-owner-turnover); state="$dir/state"
  cat > "$dir/round.sh" <<'SH'
. "$1"
WORKER_COMPLETION_OWNER=$$
WORKER_COMPLETION_OWNER_IDENTITY=
WORKER_COMPLETION_RUN_PID=$$
WORKER_COMPLETION_PROGRESS_AT=$((SECONDS+300))
WORKER_COMPLETION_LOCK="$STATE/.watch-worker-completion.lock"
fm_lock_try_acquire "$WORKER_COMPLETION_LOCK" || exit 1
trap 'fm_lock_release "$WORKER_COMPLETION_LOCK"' EXIT
worker_completion_owner_current() { [ ! -f "$FM_HOME/yielded" ]; }
worker_completion_visit_stamp() {
  echo "$1" >> "$FM_HOME/visits"
  if [ "$1" = "$FM_YIELD_AFTER" ]; then : > "$FM_HOME/yielded"; fi
}
fm_epoch_seconds_to() { printf -v "$1" '%s' "$FM_VISIT_TIME"; }
worker_completion_tick
SH
  local task
  for task in a b c; do
    printf 'kind=scout\nbackend=tmux\nspawn_gen=g1\n' > "$state/$task.meta"
    printf 'park_phase=parked\nspawn_gen=g1\n' > "$state/$task.parked"
    printf 'paused: waiting for input\n' > "$state/$task.status"
  done
  completion_round() {
    rm -f "$dir/yielded"
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/config" \
      FM_YIELD_AFTER="$1" FM_VISIT_TIME="$2" bash "$dir/round.sh" "$WATCH" || fail 'completion rotation failed'
  }
  completion_round a 1900000000
  [ ! -e "$state/.watch-worker-completion.done" ] || fail 'a partial pass was reported as complete'
  completion_round b 1900000001
  completion_round '' 1900000002
  [ "$(cat "$dir/visits")" = $'a\nb\nc' ] || fail "turnover repeated a certified parked visit: $(tr '\n' ' ' < "$dir/visits")"
  # Another change puts a worker back at the head. The still valid rows
  # behind an interrupted pass must keep their original expiry.
  mkdir -p "$state/a.inbox" "$state/b.inbox"
  printf 'new\n' > "$state/a.inbox/001.msg"
  printf 'next\n' > "$state/b.inbox/001.msg"
  completion_round a 1900000003
  completion_round '' 1900000004
  [ "$(cat "$dir/visits")" = $'a\nb\nc\na\nb' ] || fail 'a new message was skipped or an unvisited cached row was lost'
  completion_round '' 1900000602
  [ "$(cat "$dir/visits")" = $'a\nb\nc\na\nb\nc' ] || fail 'an interrupted pass renewed another task past its deadline'
  pass 'completion handoff keeps only verified visits and preserves expiry and changed inputs'
}

test_worker_completion_reuses_parked_visit() {
  local dir state out
  dir=$(make_case completion-parked-cache); state="$dir/state"
  mkdir -p "$state/probe.inbox" "$state/probe.jobs"
  printf 'kind=scout\nbackend=tmux\nspawn_gen=g1\n' > "$state/probe.meta"
  printf 'park_phase=parked\nspawn_gen=g1\n' > "$state/probe.parked"
  printf 'paused: until 2030-01-01T00:00Z\n' > "$state/probe.status"
  printf '1893455900\n' > "$dir/now"
  cat > "$dir/pass.sh" <<'SH'
. "$1"
WORKER_COMPLETION_OWNER=$$
WORKER_COMPLETION_OWNER_IDENTITY=
worker_completion_owner_current() { :; }
fm_backlog_meta_spawn_gen_optional() { FM_BACKLOG_META_SPAWN_GEN=g1; }
fm_epoch_seconds_to() { read -r "$1" < "$FM_HOME/now"; }
worker_completion_visit_stamp() {
  printf 'visit\n' >> "$FM_HOME/visits"
  if [ -f "$FM_HOME/sample-mode" ]; then
    mkdir -p "$STATE/worker-inventory"
    printf '%s\tg1\ttarget\t%s\tpaused\t-\n' "$(cat "$FM_HOME/now")" "$(cat "$FM_HOME/sample-mode")" > "$STATE/worker-inventory/$1"
  fi
}
worker_wait_park() { printf 'stop\n' >> "$FM_HOME/stops"; }
worker_completion_tick
SH
  run_pass() { FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/config" bash "$dir/pass.sh" "$WATCH"; }
  run_pass || fail 'parked completion pass failed'
  run_pass || fail 'parked completion pass failed'
  [ "$(wc -l < "$dir/visits")" -eq 1 ] || fail 'unchanged parked worker was visited again'
  printf 'message\n' > "$state/probe.inbox/001.msg"
  run_pass || fail 'inbox pass failed'
  printf '{"state":"done"}\n' > "$state/probe.jobs/job.json"
  run_pass || fail 'job pass failed'
  printf 'paused: until 2030-01-01T00:00Z changed\n' >> "$state/probe.status"
  run_pass || fail 'status pass failed'
  [ "$(wc -l < "$dir/visits")" -eq 4 ] || fail 'changed parked inputs were not visited'
  printf '1893456000\n' > "$dir/now"
  run_pass || fail 'deadline pass failed'
  [ "$(wc -l < "$dir/visits")" -eq 5 ] || fail 'due parked deadline was skipped'
  printf 'park_phase=stopping\nspawn_gen=g1\n' > "$state/probe.parked"
  run_pass || fail 'stopping pass failed'
  run_pass || fail 'stopping pass failed'
  [ "$(wc -l < "$dir/stops")" -eq 2 ] || fail 'stopping park was not retried on the next pass'
  printf 'kind=scout\nbackend=herdr\nspawn_gen=g1\nwindow=target\n' > "$state/probe.meta"
  printf 'park_phase=parked\nspawn_gen=g1\n' > "$state/probe.parked"
  printf 'paused: waiting\n' > "$state/probe.status"
  printf 'unknown\n' > "$dir/sample-mode"
  run_pass || fail 'unknown Herdr observation failed'
  run_pass || fail 'unknown Herdr observation failed'
  [ "$(wc -l < "$dir/visits")" -eq 9 ] || fail 'unknown Herdr observation was reused'
  printf 'dead\n' > "$dir/sample-mode"
  run_pass || fail 'confirmed Herdr observation failed'
  run_pass || fail 'confirmed Herdr observation failed'
  run_pass || fail 'confirmed Herdr observation failed'
  [ "$(wc -l < "$dir/visits")" -eq 11 ] || fail 'confirmed Herdr observation was not reused'
  printf 'paused: [wait-task=dependency] waiting\n' > "$state/probe.status"
  printf 'working: fixture\n' > "$state/dependency.status"
  mkdir -p "$dir/data"
  : > "$dir/data/backlog.md"; : > "$dir/data/archive.md"
  python3 "$ROOT/bin/fm-watch-inputs.py" backlog-config "$dir/data" > "$state/.watch-backlog-source"
  printf '%s\n' "$dir/data/archive.md" >> "$state/.watch-backlog-source"
  run_pass || fail 'dependency wait pass failed'
  run_pass || fail 'dependency wait pass failed'
  [ "$(wc -l < "$dir/visits")" -eq 12 ] || fail 'unchanged dependency was not reused'
  printf 'done: fixture\n' >> "$state/dependency.status"
  run_pass || fail 'changed dependency pass failed'
  [ "$(wc -l < "$dir/visits")" -eq 13 ] || fail 'changed dependency was not visited'
  printf 'paused: [wait-pid=123] waiting\n' > "$state/probe.status"
  run_pass || fail 'process wait pass failed'
  run_pass || fail 'process wait pass failed'
  [ "$(wc -l < "$dir/visits")" -eq 15 ] || fail 'process wait without a stable identity was reused'
  mkdir -p "$state/primary-actions/probe"
  printf 'paused: [wait-action=review] waiting\n' > "$state/probe.status"
  printf 'open\n' > "$state/primary-actions/probe/review"
  run_pass || fail 'action wait pass failed'
  run_pass || fail 'action wait pass failed'
  [ "$(wc -l < "$dir/visits")" -eq 16 ] || fail 'unchanged action wait was not reused'
  printf 'resolved\n' > "$state/primary-actions/probe/review"
  run_pass || fail 'changed action pass failed'
  [ "$(wc -l < "$dir/visits")" -eq 17 ] || fail 'changed action wait was not visited'
  printf 'paused: [wait-pid=123] old wait\nresolved: finished\npaused: ordinary wait\n' > "$state/probe.status"
  run_pass || fail 'historical process wait pass failed'
  run_pass || fail 'historical process wait pass failed'
  [ "$(wc -l < "$dir/visits")" -eq 18 ] || fail 'resolved process wait prevented reuse'
  printf 'paused [key=live]: [wait-pid=123] waiting\nresolved [key=other]: unrelated\n' > "$state/probe.status"
  run_pass || fail 'keyed process wait pass failed'
  run_pass || fail 'keyed process wait pass failed'
  [ "$(wc -l < "$dir/visits")" -eq 20 ] || fail 'unresolved keyed process wait was reused'
  printf 'paused: load1 < 2 old wait\nresolved: finished\npaused: ordinary wait\n' > "$state/probe.status"
  run_pass || fail 'historical load wait pass failed'
  run_pass || fail 'historical load wait pass failed'
  [ "$(wc -l < "$dir/visits")" -eq 21 ] || fail 'resolved load wait prevented reuse'
  printf 'paused: load1 < 2 waiting\n' > "$state/probe.status"
  run_pass || fail 'active load wait pass failed'
  run_pass || fail 'active load wait pass failed'
  [ "$(wc -l < "$dir/visits")" -eq 23 ] || fail 'active load wait was reused'
  pass 'parked completion visits are reused across processes and invalidated by changed inputs and deadlines'
}

if [ "${FM_TEST_ONLY:-}" = codex-provider-failure ]; then
  test_codex_provider_failure_wakes_without_an_idle_or_status_record
  exit $?
fi

test_inventory_keeps_fresh_parked_evidence() {
  local dir
  dir=$(make_case inventory-reuse)
  cat > "$dir/scan.sh" <<'SH'
. "$1"
WATCHER_STAGE_OWNER=$$
FM_WATCH_DELIVERY_IDENTITY=
mkdir -p "$WATCH_LOCK" "$STATE/worker-inventory"
echo "$$" >"$WATCH_LOCK/pid"
fm_epoch_seconds_to now || exit 1
for ((i=1; i<=68; i++)); do
  task="saved-$i"
  printf 'kind=ship\nbackend=herdr\nwindow=default:w%s:p1\nspawn_gen=g%s\n' "$i" "$i" >"$STATE/$task.meta"
  printf 'window=default:w%s:p1\nspawn_gen=g%s\npark_phase=stopping\npark_phase=parked\n' "$i" "$i" >"$STATE/$task.parked"
  printf 'paused: waiting\n' >"$STATE/$task.status"
  printf '%s\tg%s\tdefault:w%s:p1\tdead\tpaused\ttty-%s\n' "$now" "$i" "$i" "$i" >"$STATE/worker-inventory/$task"
done
touch -t 202001010000 "$STATE"/saved-*.meta "$STATE"/saved-*.parked "$STATE"/saved-*.status || exit 1
printf 'kind=scout\nbackend=herdr\nwindow=default:w0:p1\nspawn_gen=live\n' >"$STATE/current.meta"
printf 'working: active\n' >"$STATE/current.status"
worker_review_herdr_pane() { printf '%s\n' "$1" >>"$STATE/visits"; }
worker_inventory_tick || exit 1
[ "$(cat "$STATE/visits")" = current ] || { echo 'the fresh parked inventory was republished'; exit 1; }
p="$STATE/saved-1"
check() { worker_parked_inventory_current saved-1 "$p.meta" "$1"; }
check "$((now+299))" || exit 1
if check "$((now+300))" || check "$((now-1))"; then exit 1; fi
touch "$STATE/.obligation-parked-pane-saved-1"
if check "$now"; then exit 1; fi
rm "$STATE/.obligation-parked-pane-saved-1"
touch -t 203001010000 "$p.status"
if check "$now"; then exit 1; fi
touch -t 202001010000 "$p.status"
check "$now" || exit 1
receipt="$STATE/worker-inventory/saved-1"
for condition in present unknown reused cwd-mismatch; do
  printf '%s\tg1\tdefault:w1:p1\t%s\tpaused\ttty-1\n' "$now" "$condition" >"$receipt"
  if check "$now"; then exit 1; fi
done
printf '%s\tg1\tdefault:w1:p1\tdead\tpaused\ttty-1\n' "$now" >"$receipt"
check "$now" || exit 1
printf 'park_phase=stopping\n' >>"$p.parked"
touch -t 202001010000 "$p.parked"
if check "$now"; then exit 1; fi
printf 'park_phase=parked\n' >>"$p.parked"
touch -t 202001010000 "$p.parked"
printf 'spawn_gen=other\n' >>"$p.meta"
touch -t 202001010000 "$p.meta"
if check "$now"; then exit 1; fi
SH
  FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" bash "$dir/scan.sh" "$WATCH" ||
    fail 'inventory lost a live worker, reused stale evidence or rewrote a fresh absence'
  pass 'one live visit for 68 fresh parked receipts and one active worker, with deadline and identity checks'
}

test_inventory_survives_blocked_completion() {
  local dir state
  dir=$(make_case blocked-completion); state="$dir/state"
  printf 'kind=scout\nbackend=herdr\nwindow=default:w9:p2\nspawn_gen=g1\n' > "$state/w.meta"
  printf 'working: fixture\n' > "$state/w.status"
  printf 'kind=scout\nbackend=herdr\nremote_host=remote\nspawn_gen=g1\n' > "$state/remote.meta"
  cat > "$dir/check.sh" <<'SH'
. "$1"
WATCHER_STAGE_OWNER=$$
FM_WATCH_DELIVERY_IDENTITY=
mkdir -p "$WATCH_LOCK"
echo "$$" > "$WATCH_LOCK/pid"
fm_backend_source() { :; }
fm_backend_herdr_target_observable() { :; }
fm_backend_validate_task_endpoint() { FM_BACKEND_VALIDATED_TARGET=default:w9:p2; FM_BACKEND_HERDR_SESSION=default; FM_BACKEND_HERDR_PANE=w9:p2; }
fm_backend_herdr_worker_pane_sample() { printf "present\ttty-first\n"; }
watcher_stage_start() {
  [ "$1" = inventory ] || exit 1
  ( "$2" ) || exit 1
}
mkfifo "$STATE/release"
(
  fm_lock_try_acquire "$STATE/.watch-worker-completion.lock" || exit 1
  touch "$STATE/closing"
  read -r _ < "$STATE/release"
  fm_lock_release "$STATE/.watch-worker-completion.lock"
) &
WORKER_COMPLETION_PID=$!
trap 'kill "$WORKER_COMPLETION_PID" 2>/dev/null || :' EXIT
for ((i=0; i<100; i++)); do [ ! -f "$STATE/closing" ] || break; sleep 0.05; done
[ -f "$STATE/closing" ] || exit 1
touch -t 202001010000 "$STATE/.watch-worker-completion.lock/pid"
worker_completion_start || exit 1
worker_completion_start || exit 1
[ -d "$STATE/.watch-worker-completion.lock" ] && kill -0 "$WORKER_COMPLETION_PID" || exit 1
[ "$(grep -c 'worker-completion:stalled' "$FM_WAKE_QUEUE")" = 1 ] || exit 1
[ "$(cut -f2-4 "$STATE/worker-inventory/w")" = "$(printf "g1\tdefault:w9:p2\tpresent")" ] || exit 1
[ ! -e "$STATE/worker-inventory/remote" ] && [ -s "$STATE/.watch-worker-inventory.cursor" ] || exit 1
echo done > "$STATE/release"
wait "$WORKER_COMPLETION_PID" || exit 1
trap - EXIT
for variant in interrupted replaced; do
  (
    WORKER_COMPLETION_LOCK="$STATE/.watch-worker-completion.lock"
    fm_lock_try_acquire "$WORKER_COMPLETION_LOCK" || exit 1
    WORKER_COMPLETION_OWNER=$$
    WORKER_COMPLETION_OWNER_IDENTITY=
    WORKER_COMPLETION_STARTED=$((SECONDS - 4224))
    WORKER_COMPLETION_RUN_PID=$$
    trap worker_completion_cleanup EXIT
    [ "$variant" = replaced ] || exit 143
    echo 1 > "$WATCH_LOCK/pid"
    exit 0
  )
  rc=$?
  [ "$variant:$rc" = interrupted:143 ] || [ "$variant:$rc" = replaced:0 ] || exit 1
  [ ! -e "$STATE/.watch-worker-completion.lock" ] && [ ! -e "$STATE/.watch-worker-completion.done" ] || exit 1
done
SH
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash "$dir/check.sh" "$WATCH" ||
    fail 'a stalled or replaced completion prevented independent worker evidence'
  pass 'a blocked close leaves the inventory live and stale passes impose no rest'
}

test_worker_completion_close_watchdog() {
  local dir out
  dir=$(make_case completion-watchdog)
  cat > "$dir/fakebin/bash" <<'SH'
#!/bin/bash
case "$1" in
  */fm-lavish-watch.sh) exit 0 ;;
  */fm-teardown.sh)
    [ "$3" = --watcher-close ] && [ "${6:-}" = g1 ] || exit 8
    echo "$2" >> "$FM_HOME/attempts"
    if [ -e "$FM_HOME/stall" ]; then
      trap '' TERM HUP
      echo "$$" > "$FM_HOME/closing"
      /bin/sleep 30 &
      echo "$!" > "$FM_HOME/leaf"
      wait
      exit 9
    fi
    echo "$2" >> "$FM_HOME/finished"
    exit 0 ;;
esac
exec "$FM_TEST_REAL_BASH" "$@"
SH
  chmod +x "$dir/fakebin/bash"
  cat > "$dir/check.sh" <<'SH'
FM_WORKER_CLOSE_TIMEOUT_SECS=2
. "$1"
export PATH="$FM_HOME/fakebin:$PATH"
export FM_TIMEOUT_GRACE=1
mkdir -p "$WATCH_LOCK"
fm_busy_classify_meta() { printf 'idle fixture\n'; }
fm_backlog_meta_spawn_gen_optional() { FM_BACKLOG_META_SPAWN_GEN=g1; }
codex_weekly_refresh() { :; }
codex_weekly_quiet_notice() { :; }
watcher_stage_start() { :; }
worker_wait_park() { touch "$FM_HOME/parked"; }
CHECK_INTERVAL=300
FM_WATCH_DELIVERY_IDENTITY=
printf 'kind=scout\nspawn_gen=g1\n' > "$STATE/a.meta"
printf 'done: fixture\n' > "$STATE/a.status"
printf 'preserved work\n' > "$FM_HOME/work"
for mode in deadline owner pass; do
  rm -f "$FM_HOME/leaf" "$FM_HOME/finished" "$FM_HOME/attempts" "$STATE/.watch-worker-completion.done"
  : > "$FM_HOME/stall"
  WATCHER_PID=$$
  if [ "$mode" != deadline ]; then
    WORKER_CLOSE_TIMEOUT=60
    if [ "$mode" = owner ]; then /bin/sleep 40 & WATCHER_PID=$!; fi
  fi
  echo "$WATCHER_PID" > "$WATCH_LOCK/pid"
  (worker_completion_run) &
  runner=$!
  for ((i=0; i<300; i++)); do [ ! -s "$FM_HOME/leaf" ] || break; sleep .05; done
  [ -s "$FM_HOME/leaf" ] || { echo "$mode: did not enter teardown"; exit 1; }
  read -r leaf < "$FM_HOME/leaf"
  read -r closing < "$FM_HOME/closing"
  case "$mode" in
    owner) kill "$WATCHER_PID"; wait "$WATCHER_PID" 2>/dev/null || :; WATCHER_PID=$$; echo "$$" > "$WATCH_LOCK/pid" ;;
    pass) kill -KILL "$runner"; wait "$runner" 2>/dev/null || : ;;
  esac
  (worker_completion_run) || exit 1
  [ "$(wc -l < "$FM_HOME/attempts")" -eq 1 ] || { echo "$mode: two concurrent teardowns"; exit 1; }
  for ((i=0; i<240; i++)); do
    if ! fm_pid_alive "$leaf" && ! fm_pid_alive "$closing" && ! fm_pid_alive "$runner"; then break; fi
    sleep .05
  done
  if [ "$i" = 240 ]; then
    echo "$mode: automatic close outlived its bound"
    for pid in "$leaf" "$closing" "$runner"; do fm_pid_alive "$pid" && kill -KILL "$pid"; done
    exit 1
  fi
  wait "$runner" 2>/dev/null || :
  [ ! -f "$STATE/.watch-worker-completion.done" ] && [ ! -f "$FM_HOME/parked" ] &&
    [ ! -e "$STATE/.worker-close-refused-a" ] && [ -s "$STATE/a.meta" ] &&
    [ "$(cat "$FM_HOME/work")" = 'preserved work' ] || { echo "$mode: interrupted close was committed"; exit 1; }
  rm "$FM_HOME/stall"
  WORKER_COMPLETION_PID=
  worker_completion_start || exit 1
  wait "$WORKER_COMPLETION_PID" || exit 1
  [ "$(cat "$FM_HOME/finished")" = a ] && [ -s "$STATE/.watch-worker-completion.done" ] &&
    [ ! -e "$STATE/.watch-worker-completion.lock" ] || { echo "$mode: successor failed"; exit 1; }
done
grep -q 'worker-completion:close' "$FM_WAKE_QUEUE" || exit 1
SH
  out=$(FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" FM_TEST_REAL_BASH="$(command -v bash)" \
    bash "$dir/check.sh" "$WATCH" 2>&1) || fail "close watchdog: $out"
  pass 'automatic close is bounded across watcher and pass loss, preserving work for a single successor'
}

test_worker_completion_inherited_guard() {
  local dir out
  dir=$(make_case completion-inherited)
  # An inherited descriptor can outlive both the pass and its supervisor.
  # The stale PID is never a signal target or authority to take this lock.
  cat > "$dir/check.sh" <<'SH'
. "$1"
WATCHER_PID=$$ FM_WATCH_DELIVERY_IDENTITY=
mkdir -p "$WATCH_LOCK"
echo "$$" > "$WATCH_LOCK/pid"
watcher_stage_start() { :; }
codex_weekly_refresh() { : > "$STATE/quota-observed"; }
codex_weekly_quiet_notice() { :; }
worker_completion_tick() { touch "$STATE/visited"; }
python3 - "$STATE" <<'PY' &
import fcntl, os, pathlib, sys, time
state = pathlib.Path(sys.argv[1])
guard = state / ".watch-worker-close.guard"
with guard.open("w") as locked:
    fcntl.flock(locked, fcntl.LOCK_EX)
    locked.write("99999999\n")
    locked.flush()
    os.utime(guard, (1, 1))
    (state / "held").touch()
    for _ in range(400):
        if (state / "release").exists():
            break
        time.sleep(.05)
PY
holder=$!
trap 'touch "$STATE/release"; wait "$holder" 2>/dev/null || :' EXIT
for ((i=0; i<200; i++)); do [ ! -f "$STATE/held" ] || break; sleep .05; done
[ -f "$STATE/held" ] || exit 1
worker_completion_start && wait "$WORKER_COMPLETION_PID" || exit 1
[ -f "$STATE/quota-observed" ] && [ ! -e "$STATE/.watch-worker-completion.lock/pid" ] &&
  [ "$(cat "$STATE/.watch-worker-completion.waiting")" = "$WATCHER_PID" ] || exit 1
[ ! -e "$STATE/visited" ] && [ ! -e "$STATE/.watch-worker-completion.done" ] &&
  grep -q 'worker-completion:stalled.*guard' "$FM_WAKE_QUEUE" && kill -0 "$holder" || exit 1
touch "$STATE/release"
wait "$holder" || exit 1
trap - EXIT
worker_completion_start && wait "$WORKER_COMPLETION_PID" || exit 1
[ -f "$STATE/visited" ] && [ -f "$STATE/.watch-worker-completion.done" ] &&
  [ ! -e "$STATE/.watch-worker-completion.waiting" ]
SH
  out=$(FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" bash "$dir/check.sh" "$WATCH" 2>&1) \
    || fail "completion with inherited guard: $out"
  pass 'a remaining close guard alarms without overlapping or signalling the holder and clears after release'
}

test_worker_completion_pass_rests_without_record_changes() {
  local dir state out
  dir=$(make_case completion-rest); state="$dir/state"
  printf 'kind=ship\n' > "$state/w.meta"
  printf 'working: fixture\n' > "$state/w.status"
  # shellcheck disable=SC2016 # Expanded by the inner shell.
  out=$(FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_WORKER_COMPLETION_REST_SECS=30 bash -c '
    . "$1/bin/fm-watch.sh"
    mark="$STATE/.watch-worker-completion.done"
    old() { touch -t 202001010000 "$@"; }
    expect() {  # <0|1> <case>
      rc=0; worker_completion_rested || rc=1
      [ "$rc" = "$1" ] || { printf "%s\n" "$2"; exit 1; }
    }
    expect 0 "a first pass waited for a previous one"
    old "$STATE/w.meta" "$STATE/w.status"
    now=$(date +%s)
    printf "%s 5\n" "$now" > "$mark"
    expect 1 "a pass ran again at once with no worker record changed"
    printf "%s 5\n" "$((now - 31))" > "$mark"
    expect 0 "a pass waited past its rest"
    printf "%s 40\n" "$((now - 31))" > "$mark"
    expect 1 "a slow pass rested less than it ran"
    printf "%s 4224\n" "$((now - 61))" > "$mark"
    expect 0 "a stalled pre-upgrade teardown delayed the next pass for over an hour"
    printf "%s 5\n" "$now" > "$mark"
    old "$mark"
    printf "done: fixture\n" > "$STATE/w.status"
    expect 0 "a changed worker status waited for the rest"
    mkdir -p "$STATE/w.inbox" "$STATE/w.jobs"
    old "$STATE/w.meta" "$STATE/w.status" "$STATE/w.inbox" "$STATE/w.jobs"
    printf "%s 5\n" "$now" > "$mark"; old "$mark"
    printf "message\n" > "$STATE/w.inbox/001.msg"
    expect 0 "a new inbox message waited for the rest"
    old "$STATE/w.inbox" "$STATE/w.inbox/001.msg"
    printf "%s 5\n" "$now" > "$mark"; old "$mark"
    printf "{}\n" > "$STATE/w.jobs/job.json"
    expect 0 "a changed job waited for the rest"
    old "$STATE/w.jobs" "$STATE/w.jobs/job.json"
    printf "%s 5\n" "$now" > "$mark"
    printf "w\tsignature\t%s\t%s\t0\t0\t0\n" "$((now - 1))" "$((now - 1))" > "$STATE/.watch-scan-completion"
    expect 0 "a due completion deadline waited for the rest"
    printf "garbage\n" > "$mark"
    expect 0 "an unreadable mark held the pass back"
  ' _ "$ROOT" 2>&1) || fail "completion rest: $out"
  pass 'the completion pass rests unless a worker record changed'
}

# Real incident (8 Dec): finished workers waited 21-31 minutes for their
# panes to close while each pass took up to ten minutes in fixed order.
test_worker_completion_visits_changed_workers_first() {
  local dir state out
  dir=$(make_case completion-order); state="$dir/state"
  for w in a b c d; do printf 'kind=ship\n' > "$state/$w.meta"; printf 'working: fixture\n' > "$state/$w.status"; done
  touch -t 202001010000 "$state"/*.meta "$state"/*.status
  # shellcheck disable=SC2016 # Expanded by the inner shell.
  out=$(FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash -c '
    . "$1/bin/fm-watch.sh"
    roster=("$STATE"/*.meta)
    names() { local m r=""; for m in "${WORKER_COMPLETION_ORDER[@]}"; do m=${m##*/}; r="$r${m%.meta}"; done; printf "%s %s\n" "$r" "$WORKER_COMPLETION_CHANGED"; }
    worker_completion_order 1; names
    for w in a b c d; do worker_completion_visit_stamp "$w"; done
    touch -t 202101010000 "$STATE"/worker-visited/*
    worker_completion_order 1; names
    printf "done: fixture\n" > "$STATE/d.status"
    : > "$STATE/a.turn-ended"
    worker_completion_order 1; names
    # A pass cut short after visiting a still owes d its early visit.
    worker_completion_visit_stamp a
    worker_completion_order 1; names
    rm -f "$STATE/c.meta"
    worker_completion_order 1; [ ! -e "$STATE/worker-visited/c" ] || echo "stale visit stamp kept"
  ' _ "$ROOT" 2>&1) || fail "completion order: $out"
  [ "$out" = $'bcda 4\nbcda 0\ndabc 2\ndbca 1' ] || fail "changed workers were not visited first, each once: $out"
  pass 'the completion pass visits first the workers changed since their own last visit, even after a cut pass, then resumes its rotation'
}

# Real incident (10 Dec): a finished worker kept its pane over an hour. Its
# close was deferred because the watcher that started it ended its cycle
# meanwhile, and each later pass reached the worker only after a whole
# rotation, again late in a short cycle.
test_deferred_close_is_retried_first() {
  local dir state out
  dir=$(make_case deferred-close-first); state="$dir/state"
  mkdir -p "$dir/bin" "$state/worker-visited"
  for w in a b; do
    printf 'kind=scout\nspawn_gen=g1\n' > "$state/$w.meta"
    printf 'done: fixture\n' > "$state/$w.status"
    printf '1\n' > "$state/worker-visited/$w"
  done
  touch -t 202001010000 "$state"/*.meta "$state"/*.status
  touch -t 202101010000 "$state"/worker-visited/*
  cat > "$dir/bin/bash" <<'SH'
#!/bin/bash
case "$1" in
  */fm-teardown.sh)
    printf '%s ' "$2" >> "$FM_HOME/closes"
    if [ "$2" = a ] && [ -e "$FM_HOME/cut-once" ]; then rm -f "$FM_HOME/owner-current" "$FM_HOME/cut-once"; fi
    exit 75
    ;;
  */fm-lavish-watch.sh) exit 0 ;;
esac
exec "$FM_TEST_REAL_BASH" "$@"
SH
  chmod +x "$dir/bin/bash"
  # shellcheck disable=SC2016 # Expanded by the inner shell.
  out=$(FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_TEST_REAL_BASH="$(command -v bash)" bash -c '
    . "$1/bin/fm-watch.sh"
    export PATH="$FM_HOME/bin:$PATH"
    WORKER_COMPLETION_OWNER=$$
    WORKER_COMPLETION_OWNER_IDENTITY=
    worker_completion_owner_current() { [ -e "$FM_HOME/owner-current" ]; }
    fm_backlog_meta_spawn_gen_optional() { FM_BACKLOG_META_SPAWN_GEN=g1; }
    fm_busy_classify_meta() { printf "idle fixture\n"; }
    : > "$FM_HOME/owner-current"; : > "$FM_HOME/cut-once"
    worker_completion_tick || exit 1
    : > "$FM_HOME/owner-current"
    worker_completion_tick || exit 1
    cat "$FM_HOME/closes"
  ' _ "$ROOT" 2>&1) || fail "deferred close: $out"
  [ "$out" = 'a a b ' ] || fail "a close deferred by the end of its watcher was not retried first: $out"
  pass 'a close deferred because its watcher ended is retried first by the next watcher'
}

test_worker_completion_does_not_wait_for_park() {
  local dir state out
  dir=$(make_case slow-worker-park); state="$dir/state"
  mkdir -p "$dir/bin"
  printf 'kind=ship\nspawn_gen=g1\n' > "$state/a.meta"
  printf 'paused [at=100]: until 2099-01-01T00:00Z\n' > "$state/a.status"
  printf 'spawn_gen=g1\npark_phase=stopping\n' > "$state/a.parked"
  printf 'kind=other\nspawn_gen=g2\n' > "$state/b.meta"
  cat > "$dir/bin/bash" <<'SH'
#!/bin/bash
case "$1:$2:$3:$4" in
  */fm-control.sh:a:park:--when-idle)
    printf 'started\n' >> "$FM_HOME/park-starts"
    for ((i=0; i<600; i++)); do
      [ ! -e "$FM_HOME/release-park" ] || break
      /bin/sleep .1
    done
    [ -e "$FM_HOME/release-park" ] || exit 1
    : > "$FM_HOME/park-finished"
    printf "park_phase=parked\n" >> "$FM_STATE_OVERRIDE/a.parked"
    exit 0
    ;;
esac
exec "$FM_TEST_REAL_BASH" "$@"
SH
  cat > "$dir/bin/timeout" <<'SH'
#!/bin/bash
# Use the portable watchdog, shortening only the controller's old deadline.
. "$FM_TEST_TIMEOUT_LIB"
FM_TIMEOUT_GRACE=$2
budget=$3
if [ "${10:-}:${11:-}:${12:-}" = "$FM_TEST_CONTROL:a:park" ]; then budget=1; fi
shift 3
fm_run_bash_timeout "$budget" "$@"
SH
  chmod +x "$dir/bin/bash" "$dir/bin/timeout"
  # shellcheck disable=SC2016 # Expanded by the inner shell.
  out=$(FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_TEST_REAL_BASH="$(command -v bash)" bash -c '
    . "$1/bin/fm-watch.sh"
    export PATH="$FM_HOME/bin:$PATH"
    WORKER_COMPLETION_OWNER=$$
    WORKER_COMPLETION_OWNER_IDENTITY=
    worker_completion_owner_current() { :; }
    unset FM_TIMEOUT_ACTIVE_RESULT FM_TIMEOUT_MECHANISM_OVERRIDE
    export FM_TIMEOUT_GRACE=1 FM_TEST_TIMEOUT_LIB="$1/bin/fm-timeout-lib.sh" FM_TEST_CONTROL="$1/bin/fm-control.sh"
    worker_completion_tick || exit 1
    for ((i=0; i<200; i++)); do
      [ ! -s "$FM_HOME/park-starts" ] || break
      /bin/sleep .1
    done
    if [ -s "$FM_HOME/park-starts" ] && [ ! -f "$FM_HOME/park-finished" ] &&
       [ -f "$STATE/worker-visited/b" ]; then
      worker_completion_tick || exit 1
      result=0
      if [ "$(wc -l < "$FM_HOME/park-starts")" -ne 1 ]; then
        printf "%s\n" "one worker acquired multiple park owners"
        result=1
      fi
    else
      for marker in "$FM_HOME/park-starts" "$FM_HOME/park-finished" "$STATE/worker-visited/b"; do
        if [ -e "$marker" ]; then printf "%s exists\n" "$marker"; else printf "%s missing\n" "$marker"; fi
      done
      if [ -f "$TRIAGE_LOG" ]; then cat "$TRIAGE_LOG"; fi
      result=1
    fi
    /bin/sleep 3
    : > "$FM_HOME/release-park"
    wait
    if [ ! -f "$FM_HOME/park-finished" ] || ! fm_task_parking_confirmed "$STATE/a.parked"; then
      printf "%s\n" "the controller did not finish its saved park after the former deadline"
      result=1
    fi
    # A later pass adopts an interrupted stop even if its declared job has
    # finished and a response was saved in the meantime.
    printf "spawn_gen=g1\npark_phase=stopping\n" > "$STATE/a.parked"
    printf "paused [at=100] [wait-job=build]: waiting for build\n" > "$STATE/a.status"
    mkdir -p "$STATE/a.jobs" "$STATE/a.inbox"
    printf "{\"state\":\"done\"}\n" > "$STATE/a.jobs/build.json"
    printf "pending response\n" > "$STATE/a.inbox/001.msg"
    worker_completion_tick || exit 1
    wait
    if ! fm_task_parking_confirmed "$STATE/a.parked" || [ ! -f "$STATE/a.inbox/001.msg" ]; then
      printf "%s\n" "the sweep did not recover a stopping worker after its wait changed"
      result=1
    fi
    exit "$result"
  ' _ "$ROOT" 2>&1) || fail "later worker did not get a fresh observation during the slow park: $out"
  pass 'an ongoing automatic park leaves later workers observable and finishes past the former deadline'
}

# Real incident (8 Dec): with about 60 parked workers, the pass asked Herdr
# about each one's long-gone pane every time, some 20 s per pass.
test_parked_pane_absence_is_not_asked_again() {
  local dir state out
  dir=$(make_case parked-absence); state="$dir/state"
  printf 'kind=ship\nbackend=tmux\nbackend=herdr\nremote_host=old\nremote_host=\nspawn_gen=g1\n' > "$state/w.meta"
  printf 'spawn_gen=g1\npark_phase=parked\n' > "$state/w.parked"
  # shellcheck disable=SC2016 # Expanded by the inner shell.
  out=$(FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash -c '
    . "$1/bin/fm-watch.sh"
    worker_completion_owner_current() { :; }
    fm_backlog_meta_spawn_gen_optional() { FM_BACKLOG_META_SPAWN_GEN=g1; }
    fm_backend_source() { :; }
    fm_backend_herdr_target_observable() { :; }
    fm_backend_validate_task_endpoint() { printf x >> "$STATE/asked"; FM_BACKEND_VALIDATED_TARGET=default:w9:p2; FM_BACKEND_HERDR_SESSION=default; FM_BACKEND_HERDR_PANE=w9:p2; }
    fm_backend_herdr_worker_pane_sample() { printf "%s\t%s\n" "$FM_TEST_PRESENCE" "${FM_TEST_TERMINAL:--}"; }
    mkdir() {
      if [ "${2:-}" = "$STATE/worker-inventory" ]; then printf x >> "$STATE/inventory-mkdir"; fi
      command mkdir "$@"
    }
    receipt="$STATE/worker-inventory/w"
    [ ! -e "${receipt%/*}" ] || exit 1
    FM_TEST_PRESENCE=present FM_TEST_TERMINAL=tty-first worker_review_herdr_pane w "$STATE/w.meta" g1 paused || exit 1
    IFS=$'"'"'\t'"'"' read -r stamp generation target presence current terminal < "$receipt" || exit 1
    [ "$stamp" -gt 1 ] && [ "$generation:$target:$presence:$current:$terminal" = "g1:default:w9:p2:present:paused:tty-first" ] || {
      echo "the first observation did not create a dated receipt for its terminal"
      exit 1
    }
    printf "1\tg1\tdefault:w9:p2\tpresent\tpaused\ttty-first\n" > "$receipt"
    FM_TEST_PRESENCE=dead worker_review_herdr_pane w "$STATE/w.meta" g1 paused || exit 1
    FM_TEST_PRESENCE=present worker_review_herdr_pane w "$STATE/w.meta" g1 paused || exit 1
    IFS=$'"'"'\t'"'"' read -r stamp generation target presence current terminal < "$receipt" || exit 1
    [ "$stamp" -gt 1 ] && [ "$generation:$target:$presence:$current:$terminal" = "g1:default:w9:p2:dead:paused:tty-first" ] || {
      echo "the cached absence did not refresh the existing receipt and preserve its terminal"
      exit 1
    }
    printf "%s %s\n" "$(cat "$STATE/asked")" "$(cut -f2-4 "$receipt")"
    rm -f "$STATE/w.parked"
    FM_TEST_PRESENCE=present FM_TEST_TERMINAL=tty-next worker_review_herdr_pane w "$STATE/w.meta" g1 working || exit 1
    printf "%s\n" "$(cat "$STATE/asked")"
    IFS=$'"'"'\t'"'"' read -r stamp generation target presence current terminal < "$receipt" || exit 1
    [ "$generation:$target:$presence:$current:$terminal" = "g1:default:w9:p2:reused:working:tty-first" ] || {
      echo "a reused pane replaced the terminal bound to the original launch"
      exit 1
    }
    fm_backend_validate_task_endpoint() { echo "an excluded endpoint was validated"; exit 1; }
    for fields in "" "backend=tmux" "backend=unknown" "backend=herdr\nbackend=tmux" "backend=herdr\nremote_host=remote"; do
      printf "%b\n" "$fields" > "$STATE/excluded.meta"
      set -T
      trap "if [ \"\$BASH_SUBSHELL\" -gt 0 ]; then printf x >> \"\$STATE/inventory-subshells\"; fi" DEBUG
      worker_review_herdr_pane excluded "$STATE/excluded.meta" g1 paused || exit 1
      trap - DEBUG
      set +T
      [ ! -e "$STATE/worker-inventory/excluded" ] || { echo "an excluded endpoint was inventoried"; exit 1; }
    done
    [ ! -s "$STATE/inventory-subshells" ] || { echo "excluded endpoints started inventory subshells"; exit 1; }
    saved_receipt=$(cat "$receipt")
    mv "${receipt%/*}" "$STATE/saved-inventory" && ln -s "$STATE/saved-inventory" "${receipt%/*}" || exit 1
    fm_backend_validate_task_endpoint() { return 1; }
    if FM_TEST_PRESENCE=present worker_review_herdr_pane w "$STATE/w.meta" g1 paused; then
      echo "the observation accepted a symbolic inventory directory"
      exit 1
    fi
    [ "$(cat "$STATE/saved-inventory/w")" = "$saved_receipt" ] || { echo "the symbolic directory receipt was changed"; exit 1; }
    [ "$(cat "$STATE/inventory-mkdir")" = x ] || { echo "a receipt recreated the existing inventory directory"; exit 1; }
  ' _ "$ROOT" 2>&1) || fail "parked absence: $out"
  [ "$out" = $'xx g1\tdefault:w9:p2\tdead\nxxx' ] || fail "a gone pane of a parked launch was asked about again, or a live one was not: $out"
  pass 'a parked launch whose pane was seen gone is not asked about again until it is no longer parked'
  pass 'inventory skips legacy, non-Herdr and remote endpoints without subshells'
  pass 'local Herdr observations reuse their inventory directory and refresh dated receipts for the original terminal'
}

test_superseded_park_receipt_is_retired() {
  local dir state out
  dir=$(make_case superseded-park); state="$dir/state"
  mkdir -p "$dir/data"
  # shellcheck disable=SC2016 # Expanded by the inner shell.
  out=$(FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data" bash -c '
    . "$1/bin/fm-watch.sh"
    receipt="$STATE/w.parked"
    printf "spawn_gen=s-old\npark_phase=stopping\npark_phase=parked\n" > "$receipt"
    ! worker_park_receipt_retire_superseded w s-old || { echo "the current launch lost its receipt"; exit 1; }
    ! worker_park_receipt_retire_superseded w "" || { echo "an unknown launch retired a receipt"; exit 1; }
    mkdir -p "$STATE/.control-w.lock" && printf "%s\n" "$$" > "$STATE/.control-w.lock/pid"
    ! worker_park_receipt_retire_superseded w s-new || { echo "a running resume lost its receipt"; exit 1; }
    rm -rf "$STATE/.control-w.lock"
    worker_park_receipt_retire_superseded w s-new || { echo "an earlier launch kept its receipt"; exit 1; }
    [ ! -e "$receipt" ] || { echo "the earlier receipt stayed in state"; exit 1; }
    ls "$FM_DATA_OVERRIDE/w"/parked-superseded.* >/dev/null || { echo "the earlier receipt was not kept"; exit 1; }
    printf "park_phase=parked\n" > "$receipt"
    ! worker_park_receipt_retire_superseded w s-new || { echo "a receipt without a launch was retired"; exit 1; }
  ' _ "$ROOT" 2>&1) || fail "superseded park receipt: $out"
  pass "a park receipt from an earlier launch is retired unless a lifecycle step runs"
}

wait_for_completed_job_notice() {  # <state>
  local state=$1 i=0
  while [ "$i" -lt 600 ]; do
    if grep -Fq 'Recheck the waiting condition and resume' "$state/parked.inbox/001.msg" 2>/dev/null; then
      [ ! -e "$state/parked.inbox/002.msg" ]
      return
    fi
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

test_completed_job_is_not_starved_by_a_later_wake() {
  local dir state started FM_HOME FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE
  started=$(date +%s)
  dir=$(bg_job_paused_case bg-job-later-wake \
    "paused [at=$started]: [wait-job=build] until $(iso_utc_at "$(( started + 600 ))"): wait for build")
  state="$dir/state"
  export FM_HOME="$dir" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config"
  mkdir -p "$state/parked.jobs"
  printf '{"state":"done","exit_code":0}\n' > "$state/parked.jobs/build.json"
  printf 'check: operational alarm\n' > "$state/budget-operational-progress.budget-alarm"
  parked_watch_round "$state" "$dir/fakebin" "$dir/watch.out" "$dir/pane.txt" test:fm-parked exit \
    || fail "the operational alarm was not surfaced"
  wait_for_completed_job_notice "$state" || fail "later wake starved the completed job notice"
  grep -Fq 'operational alarm' "$dir/watch.out" || fail "the operational alarm was lost"
  pass "a completed job is rechecked before a later actionable wake"
}

test_completed_job_is_not_starved_by_an_early_signal() {
  local dir state started FM_HOME FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE
  started=$(date +%s)
  dir=$(bg_job_paused_case bg-job-early-signal \
    "paused [at=$started]: [wait-job=build] until $(iso_utc_at "$(( started + 600 ))"): wait for build")
  state="$dir/state"
  export FM_HOME="$dir" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config"
  mkdir -p "$state/parked.jobs"
  printf '{"state":"done","exit_code":0}\n' > "$state/parked.jobs/build.json"
  printf 'needs-decision: urgent question\n' > "$state/urgent.status"
  parked_watch_round "$state" "$dir/fakebin" "$dir/watch.out" "$dir/pane.txt" test:fm-parked exit \
    || fail "the urgent signal was not surfaced"
  wait_for_completed_job_notice "$state" || fail "early signal starved the completed job notice"
  grep -Fq 'urgent.status' "$dir/watch.out" || fail "the urgent signal was lost"
  pass "a completed job is rechecked before an early actionable signal"
}

test_paused_bg_job_until_timeout_resumes_after_the_job_ends() {
  local dir state started rec FM_HOME FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE
  started=$(date +%s)
  dir=$(bg_job_paused_case bg-job-until-running \
    "paused [key=nightly-build] [at=$started]: nightly build (background job, 600s timeout); resume when it ends, until $(iso_utc_at "$(( started + 600 ))")")
  state="$dir/state"
  export FM_HOME="$dir" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config"
  parked_watch_round "$state" "$dir/fakebin" "$dir/watch.out" "$dir/pane.txt" test:fm-parked absorb \
    || fail "a worker paused on its running background job woke before the job's timeout"
  [ "$(bg_job_stale_wakes "$state")" -eq 0 ] || fail "the running job surfaced before its timeout"
  started=$(( $(date +%s) - 180 ))
  dir=$(bg_job_paused_case bg-job-until \
    "paused [key=nightly-build] [at=$started]: nightly build (background job, 120s timeout); resume when it ends, until $(iso_utc_at "$(( started + 120 ))")")
  state="$dir/state"
  export FM_HOME="$dir" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config"
  printf '[bg failed] nightly build - Exited with code 1' > "$dir/pane.txt"
  parked_watch_round "$state" "$dir/fakebin" "$dir/watch.out" "$dir/pane.txt" test:fm-parked absorb \
    || fail "the live timed-pause resume created an unexpected human wake"
  rec="$state/parked.inbox/001.msg"
  [ -f "$rec" ] || fail "the elapsed background deadline did not enqueue its resume"
  bash -c '. "$1"; fm_task_inbox_body "$2"' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$rec" \
    | grep -F 'Recheck the waiting condition and resume' >/dev/null \
    || fail "the elapsed background deadline enqueued the wrong message"
  [ "$(cat "$state/.pause-notice-parked" 2>/dev/null)" = \
    "$(status_declared_wait_line "$state/parked.status")" ] \
    || fail "the deadline resume was not recorded against its declaration"
  [ "$(bg_job_stale_wakes "$state")" -eq 0 ] || fail "a live deadline resume also queued a human stale wake"
  mv "$rec" "$state/parked.inbox/handled/"
  printf '[bg failed] nightly build - Exited with code 1 (idle)' > "$dir/pane.txt"
  parked_watch_round "$state" "$dir/fakebin" "$dir/watch.out" "$dir/pane.txt" test:fm-parked absorb \
    || fail "the due recheck repeated instead of returning to the cadence"
  [ ! -f "$state/parked.inbox/002.msg" ] || fail "the acknowledged deadline resume was duplicated"
  pass "until set to a background job's timeout resumes the live worker once, surviving acknowledgement"
}



write_exit_picker() {  # <file>
  printf '%s\n' \
    'Background work is running' \
    'The following will stop when you exit:' \
    'shell · sleep 300' \
    '❯ 1. Exit and stop tasks' \
    '  2. Move to background and exit' \
    '  3. Stay' \
    'Enter to confirm · Esc to cancel' > "$1"
}

# The same words quoted above a normal composer. That is not a live picker.
write_quoted_exit_picker() {  # <file>
  printf '%s\n' \
    'Background work is running' \
    '❯ 1. Exit and stop tasks' \
    'Enter to confirm · Esc to cancel' \
    '╭──────────────╮' \
    '│ > next steer │' \
    '╰──────────────╯' > "$1"
}

prime_picker_window() {  # <state> <id> <window> <kind> <capture> <status-line>
  local state=$1 id=$2 window=$3 kind=$4 capture=$5 status_line=$6 key statusf
  statusf="$state/$id.status"
  printf 'window=%s\nkind=%s\nbackend=tmux\n' "$window" "$kind" > "$state/$id.meta"
  printf '%s\n' "$status_line" > "$statusf"
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-${id}_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  printf '%s' "$(hash_text "$(cat "$capture")")" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s' "$key"
}

test_exit_picker_stale_names_the_dialog() {
  local dir state fakebin out capture_file window key pid count_file
  dir=$(make_case exit-picker-stale); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; count_file="$dir/captures"
  window="test:fm-picker"
  write_exit_picker "$capture_file"
  key=$(prime_picker_window "$state" picker "$window" ship "$capture_file" 'working: parked between turns')
  printf '0\n' > "$count_file"
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CAPTURE_COUNT_FILE="$count_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 600 || fail "watcher did not surface a pane parked on the exit picker: $(cat "$out")"
  grep -F "stale: $window" "$out" >/dev/null || fail "the picker wake was not a stale wake: $(cat "$out")"
  grep -F 'blocked-on-prompt: Claude background-task exit picker' "$out" >/dev/null \
    || fail "the picker wake did not name the dialog: $(cat "$out")"
  grep -F 'possible wedge' "$out" >/dev/null && fail "the first picker stale was labeled a wedge: $(cat "$out")"
  [ "$(cat "$count_file")" -eq 1 ] || fail "the picker poll captured the pane $(cat "$count_file") times"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$(hash_text "$(cat "$capture_file")")" ] \
    || fail "the picker stale did not record the pane hash"
  unset FM_FAKE_CREW_STATE
  pass "a pane on the exit picker is a named stale, from the one capture the poll already takes"
}

test_exit_picker_wedge_keeps_climbing() {
  local dir state fakebin out capture_file window key pid n
  dir=$(make_case exit-picker-wedge); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-picker-wedge"
  write_exit_picker "$capture_file"
  key=$(prime_picker_window "$state" picker "$window" ship "$capture_file" 'working: parked between turns')
  mkdir -p "$state/picker.inbox/handled"
  printf 'pending instruction\n' > "$state/picker.inbox/001.msg"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_pane_observation "$state" "$pid"; then
    reap "$pid"; fail "a working pane on the picker exited instead of keeping the wedge timer: $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "a working pane on the picker woke before the wedge timer: $(cat "$out")"
  [ -s "$state/.stale-since-$key" ] || fail "the picker did not start the wedge timer"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the picker absorb"
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 \
    FM_WEDGE_DEMAND_INSPECT_COUNT=3 FM_TASK_INBOX_GRACE_SECS=999999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 600 || fail "the first picker wedge did not escalate: $(cat "$out")"
  grep -F 'possible wedge, escalation 1' "$out" >/dev/null || fail "the first picker wedge lost its count: $(cat "$out")"
  grep -F 'blocked-on-prompt: Claude background-task exit picker' "$out" >/dev/null \
    || fail "the first picker wedge dropped the dialog name: $(cat "$out")"
  grep -F 'demand-deep-inspection' "$out" >/dev/null && fail "escalation 1 demanded inspection: $(cat "$out")"
  ack_stopped_cycle "$state" || fail "could not acknowledge picker escalation 1"
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  printf '2\n' > "$state/.wedge-escalations-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 \
    FM_WEDGE_DEMAND_INSPECT_COUNT=3 FM_TASK_INBOX_GRACE_SECS=999999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 600 || fail "the third picker wedge did not escalate: $(cat "$out")"
  grep -F 'possible wedge, escalation 3' "$out" >/dev/null || fail "the ladder did not reach escalation 3: $(cat "$out")"
  grep -F 'demand-deep-inspection: same pane has wedge-escalated 3 times in a row - do not re-absorb on the run-step/pane state alone, blocked-on-prompt: Claude background-task exit picker' \
    "$out" >/dev/null || fail "the dialog name was not after demand-deep-inspection: $(cat "$out")"
  n=$(cat "$state/.wedge-escalations-$key" 2>/dev/null || echo 0)
  [ "$n" -eq 3 ] || fail "the escalation count was $n, not 3"
  unset FM_FAKE_CREW_STATE
  pass "a pane on the exit picker keeps the wedge ladder, and the name follows demand-deep-inspection"
}

expect_ordinary_picker_stale() {  # <state> <window> <output> <watcher-pid>
  local state=$1 window=$2 out=$3 pid=$4 reason="stale: $2"
  wait_for_exit "$pid" 600 || fail "the ordinary stale did not complete: $(cat "$out")"
  [ "$(cat "$out")" = "$reason" ] || fail "expected only the ordinary stale for $window: $(cat "$out")"
  awk -F '\t' -v window="$window" -v reason="$reason" '
    $3 == "stale" && $4 == window && $5 == reason { ordinary++ }
    END { exit !(NR == 1 && ordinary == 1) }
  ' "$state/.wake-queue" || fail "the picker produced a dialog check or lost the ordinary stale row"
}

test_quoted_exit_picker_stays_ordinary_stale() {
  local dir state fakebin out capture_file window pid
  dir=$(make_case quoted-exit-picker); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-quoted"
  write_quoted_exit_picker "$capture_file"
  prime_picker_window "$state" quoted "$window" ship "$capture_file" 'working: parked between turns' >/dev/null
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  expect_ordinary_picker_stale "$state" "$window" "$out" "$pid"
  unset FM_FAKE_CREW_STATE
  pass "picker text quoted above a composer stays an ordinary stale"
}

test_secondmate_exit_picker_stays_quiet() {
  local dir state fakebin out capture_file window pid count_file
  dir=$(make_case secondmate-exit-picker); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; count_file="$dir/captures"
  window="test:fm-picker-mate"
  write_exit_picker "$capture_file"
  prime_picker_window "$state" mate "$window" secondmate "$capture_file" 'working: the parent supervises this secondmate' >/dev/null
  printf '0\n' > "$count_file"
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CAPTURE_COUNT_FILE="$count_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_pane_observation "$state" "$pid"; then
    reap "$pid"; fail "a second mate on the exit picker woke: $(cat "$out")"
  fi
  [ ! -s "$out" ] || { reap "$pid"; fail "a second mate on the exit picker printed a wake: $(cat "$out")"; }
  [ "$(cat "$count_file")" -eq 0 ] \
    || { reap "$pid"; fail "a second mate on the exit picker was captured $(cat "$count_file") times"; }
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "a second mate on the exit picker stays quiet, and the poll does not capture the pane"
}

# The away daemon saved this name while the picker was up. Once the pane leaves
# it, the same capture the stale path already takes has to drop the name, or
# the persistence line would still say the dialog is open.
test_closed_exit_picker_drops_saved_dialog_name() {
  local dir state fakebin out capture_file window pid
  dir=$(make_case exit-picker-closed); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-picker-closed"
  printf 'idle at the prompt\n' > "$capture_file"
  prime_picker_window "$state" closer "$window" ship "$capture_file" 'working: parked between turns' >/dev/null
  printf '%s' 'Claude background-task exit picker' > "$state/.subsuper-dialog-closer"
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  expect_ordinary_picker_stale "$state" "$window" "$out" "$pid"
  [ ! -e "$state/.subsuper-dialog-closer" ] || fail "a closed picker left the saved dialog name"
  unset FM_FAKE_CREW_STATE
  pass "a closed picker drops the saved dialog name, and the stale stays ordinary"
}

# Retain the existing Bash 3.2 selector while exercising the stronger generic
# informational turn-end rule; no hosted workflow configuration changes.
test_turn_ended_churn_existing_marker_absorbed() {
  test_context_relay_progress_and_turnends_are_informational
}

# An idle worker may end a complete message without declaring a wait or result.
# Fixtures cover a request and a routine message, which can also be surfaced.
test_undeclared_worker_message_wakes() {
  local harness variant dir state pid session gen real_python text activity
  real_python=$(command -v python3)
  for variant in claude claude-routine claude-legacy codex codex-unknown; do
    harness=$variant
    case "$variant" in claude-routine|claude-legacy) harness=claude ;; codex-unknown) harness=codex ;; esac
    dir=$(make_case "undeclared-question-$variant"); state="$dir/state"
    session="$dir/session.jsonl"
    printf '{"status":"active","harness":"%s","session":"%s"}\n' "$harness" "$session" > "$dir/sessions.jsonl"
    printf 'window=test:fm-task\nkind=ship\nharness=%s\nbackend=tmux\nsessions_file=%s\n' \
      "$harness" "$dir/sessions.jsonl" > "$state/task.meta"
    if [ "$variant" = claude-legacy ]; then
      printf 'spawn_gen=current-launch\nspawned_at=2026-11-20T12:00:00Z\n' >> "$state/task.meta"
      # shellcheck disable=SC2016 # jq expands its own variable.
      jq -cn --arg session "$session" '{harness:"claude",started_at:"2026-11-20T12:00:00Z",session:$session}' > "$dir/sessions.jsonl"
    fi
    printf 'working: investigating\n' > "$state/task.status"
    text='Necesito el dato faltante para continuar.'
    [ "$variant" != claude-routine ] || text='Avancé con la investigación.'
    if [ "$harness" = claude ]; then
      gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" task)
      "$ROOT/bin/fm-busy-event.sh" apply "$state" task idle --gen "$gen" --source claude-hook --event stop
      # shellcheck disable=SC2016 # jq expands its own variable.
      jq -cn --arg text "$text" '{type:"assistant",message:{role:"assistant",content:[{type:"text",text:$text}]}}' > "$session"
    else
      cat > "$dir/fakebin/python3" <<'PYTHON'
#!/usr/bin/env bash
if [ "${1##*/}" = fm-codex-activity.py ] && [ "${2:-}" = classify ]; then
  printf '%s' "$FM_TEST_CODEX_ACTIVITY"
else
  exec "$FM_TEST_REAL_PYTHON" "$@"
fi
PYTHON
      chmod +x "$dir/fakebin/python3"
      printf '%s\n' '{"type":"event_msg","payload":{"type":"task_started","turn_id":"t1"}}' \
        '{"type":"response_item","payload":{"type":"message","role":"assistant","phase":"final_answer","content":[{"type":"output_text","text":"Necesito el dato faltante para continuar."}]}}' \
        '{"type":"event_msg","payload":{"type":"task_complete","turn_id":"t1"}}' > "$session"
      if [ "$variant" = codex-unknown ]; then
        cp "$session" "$dir/closed-session"
        printf '%s\n' '{"type":"event_msg","payload":{"type":"task_started","turn_id":"t2"}}' >> "$session"
        if python3 "$ROOT/bin/fm-worker-message.py" "$dir/sessions.jsonl" '' '' codex '' '' --codex-idle >/dev/null; then
          fail 'a newer active Codex turn was classified as idle'
        fi
        cp "$dir/closed-session" "$session"
      fi
    fi
    printf '%s\n' "$text" > "$dir/pane.txt"
    : > "$state/task.turn-ended"
    if [ "$variant" = claude-legacy ]; then
      python3 - "$state/task.turn-ended" > "$state/.seen-task_turn-ended" <<'PYLEGACY'
import os, sys
record = os.stat(sys.argv[1])
print(f'{record.st_size}:{int(record.st_mtime)}', end='')
PYLEGACY
    fi
    activity='idle codex-fixture'; [ "$variant" != codex-unknown ] || activity='unknown codex-unverified'
    watch_bg "$state" "$dir/fakebin" "$dir/out" env \
      FM_TEST_REAL_PYTHON="$real_python" FM_TEST_CODEX_ACTIVITY="$activity" FM_FAKE_CREW_STATE='state: idle · source: pane' FM_FAKE_TMUX_WINDOW=test:fm-task \
      FM_FAKE_TMUX_CURRENT_COMMAND="$harness" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt"
    pid=$!
    wait_for_exit "$pid" 600 || { reap "$pid"; fail "$harness: undeclared message did not wake the primary"; }
    grep -F 'check: worker completed a message without declared status' "$dir/out" >/dev/null \
      || fail "$variant: the wake was not routed as a primary check"
    grep -F "$text" "$state/.wake-queue" >/dev/null || fail "$variant: message excerpt was not queued"
    [ "$(awk -F '\t' '$3 == "check" && $4 == "worker-message:task" { n++ } END { print n+0 }' "$state/.wake-queue")" = 1 ] \
      || fail "$variant: the same turn end was queued more than once"
  done
  pass 'an idle worker message without a declared status wakes the primary once'
}

# A native completion signal can reach the watcher before the transcript is readable.
test_undeclared_worker_message_late_transcript() {
  local variant kind dir state pid turnover session count
  for variant in scout ship paused resumed expired; do
    kind=ship
    [ "$variant" != scout ] || kind=scout
    dir=$(make_case "undeclared-late-$variant"); state="$dir/state"
    session="$dir/session.jsonl"
    printf 'window=test:fm-task\nkind=%s\nharness=codex\nbackend=tmux\nsessions_file=%s\n' \
      "$kind" "$dir/sessions.jsonl" > "$state/task.meta"
    printf '{"status":"active","harness":"codex","session":"%s"}\n' "$session" > "$dir/sessions.jsonl"
    printf 'working: reviewed 4 of 200\n' > "$state/task.status"
    printf '%s\n' '{"type":"event_msg","payload":{"type":"task_started","turn_id":"t1"}}' \
      '{"type":"response_item","payload":{"type":"message","role":"assistant","phase":"final_answer","content":[{"type":"output_text","text":"Reviewed 4 of 200; 196 remain."}]}}' > "$session"
    printf '%s' '{"type":"event_msg","payload":' >> "$session"
    : > "$state/task.turn-ended"
    [ "$variant" != expired ] || set_mtime "$(($(date +%s) - 600))" "$state/task.turn-ended"
    turnover=$(seen_sig "$state/task.turn-ended")
    # The watcher already observed this idle pane. Keep the endpoint live
    # without letting a first-sight pane-stale wake race the turn-end checks.
    printf 'Reviewed 4 of 200; 196 remain.\n' > "$dir/pane.txt"
    printf '%s' "$(hash_text 'Reviewed 4 of 200; 196 remain.')" > "$state/.stale-test_fm-task"
    watch_bg "$state" "$dir/fakebin" "$dir/out" env \
      FM_FAKE_CREW_STATE='state: idle · source: pane' FM_FAKE_TMUX_WINDOW=test:fm-task \
      FM_FAKE_TMUX_CURRENT_COMMAND=codex FM_FAKE_TMUX_CAPTURE="$dir/pane.txt"
    pid=$!
    wait_poll_cycle "$state" "$pid" \
      || { reap "$pid"; fail "$variant: watcher woke on incomplete evidence ($(cat "$dir/out"))"; }
    [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "$variant: incomplete evidence queued a wake"; }
    if [ "$variant" = expired ]; then
      [ "$(cat "$state/.seen-task_turn-ended")" = "$turnover" ] \
        || { reap "$pid"; fail "expired turn end was not retired"; }
    else
      [ "$(cat "$state/.seen-task_turn-ended" 2>/dev/null)" != "$turnover" ] \
        || { reap "$pid"; fail "$variant: incomplete evidence consumed the only turn end"; }
    fi
    [ "$variant" != paused ] || printf 'paused: awaiting the input\n' >> "$state/task.status"
    {
      cat "$session"
      printf '%s\n' '{"type":"task_complete","turn_id":"t1"}}'
      if [ "$variant" = resumed ]; then
        printf '{"timestamp":"%s","type":"event_msg","payload":{"type":"task_started","turn_id":"t2"}}\n' \
          "$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
      fi
    } > "$dir/next-session"
    mv "$dir/next-session" "$session"
    [ "$(seen_sig "$state/task.turn-ended")" = "$turnover" ] || { reap "$pid"; fail "fixture sent another turn end"; }
    case "$variant" in
      scout|ship)
        wait_for_exit "$pid" 350 || { reap "$pid"; fail "$variant: completed transcript did not wake the primary"; }
        count=$(awk -F '\t' '$3 == "check" && $4 == "worker-message:task" { n++ } END { print n+0 }' "$state/.wake-queue")
        [ "$count" = 1 ] || fail "$variant: expected one wake for the original marker, got $count ($(cat "$dir/out"))"
        grep -F '196 remain' "$state/.wake-queue" >/dev/null || fail "$variant: missing final message"
        [ "$(cat "$state/.seen-task_turn-ended")" = "$turnover" ] || fail "$variant: reported marker is still pending" ;;
      *)
        wait_poll_cycle "$state" "$pid" \
          || { reap "$pid"; fail "$variant: worker woke after declaring or resuming ($(cat "$dir/out"))"; }
        reap "$pid"
        [ ! -s "$state/.wake-queue" ] || fail "$variant: worker was queued after declaring or resuming" ;;
    esac
  done
  pass 'late transcript evidence wakes a scout or ship once; declared, resumed, and expired turns stay quiet'
}

# New unproved turns stay quiet. Legacy queued notices without dated evidence
# remain actionable even if a later transcript looks answered or replaced.
test_undeclared_worker_message_suppression() {
  local variant dir state pid text verdict gen activity
  for variant in paused busy answered replaced truncated stale ambiguous; do
    dir=$(make_case "undeclared-quiet-$variant"); state="$dir/state"
    printf 'window=test:fm-task\nkind=ship\nharness=claude\nbackend=tmux\nsessions_file=%s\n' \
      "$dir/sessions.jsonl" > "$state/task.meta"
    printf '{"status":"active","session":"%s"}\n' "$dir/session.jsonl" > "$dir/sessions.jsonl"
    text='¿Puedes proporcionar el dato que falta?'
    [ "$variant" != replaced ] || text='Ya recibí el dato y continuaré.'
    python3 - "$dir/session.jsonl" "$text" <<'PYFIXTURE'
import json, sys
with open(sys.argv[1], 'w') as f:
    json.dump({'type': 'assistant', 'message': {'role': 'assistant', 'content': [
        {'type': 'text', 'text': sys.argv[2]}]}}, f)
    f.write('\n')
PYFIXTURE
    if [ "$variant" = answered ]; then
      printf '%s\n' '{"type":"user","message":{"role":"user","content":"El dato es 42."}}' >> "$dir/session.jsonl"
      append_wake "$state" check worker-message:task "check: worker task stopped without declared status; last message: $text"
    fi
    if [ "$variant" = replaced ]; then
      append_wake "$state" check worker-message:task 'check: worker task stopped without declared status; last message: mensaje anterior'
    fi
    [ "$variant" != truncated ] || printf '{"type":"assistant"' >> "$dir/session.jsonl"
    printf '%s\n' "$text" > "$dir/pane.txt"
    printf 'working: investigating\n' > "$state/task.status"
    [ "$variant" != paused ] || printf 'paused: waiting for a result\n' >> "$state/task.status"
    verdict='state: idle · source: pane'
    activity=idle
    if [ "$variant" = busy ]; then
      verdict='state: working · source: pane'; activity=busy
    fi
    gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" task)
    "$ROOT/bin/fm-busy-event.sh" apply "$state" task "$activity" --gen "$gen" --source claude-hook --event stop
    if [ "$variant" = stale ]; then
      printf 'spawn_gen=current-launch\n' >> "$state/task.meta"
      # shellcheck disable=SC2016 # jq expands its own variable.
      jq -cn --arg session "$dir/session.jsonl" '{status:"active",session:$session,launch:"old-launch"}' > "$dir/sessions.jsonl"
    fi
    if [ "$variant" = ambiguous ]; then
      printf 'spawn_gen=current-launch\nspawned_at=2026-11-20T12:00:00Z\n' >> "$state/task.meta"
      # shellcheck disable=SC2016 # jq expands its own variable.
      jq -cn --arg session "$dir/session.jsonl" '{harness:"claude",started_at:"2026-11-20T12:00:00Z",session:$session}' > "$dir/sessions.jsonl"
      cat "$dir/sessions.jsonl" >> "$dir/second-session"
      cat "$dir/second-session" >> "$dir/sessions.jsonl"
    fi
    : > "$state/task.turn-ended"
    if [ "$variant" = replaced ]; then
      printf '%s' "$(seen_sig "$state/task.turn-ended")" > "$state/.seen-task_turn-ended"
    fi
    watch_bg "$state" "$dir/fakebin" "$dir/out" env \
      FM_FAKE_CREW_STATE="$verdict" FM_FAKE_TMUX_WINDOW=test:fm-task \
      FM_FAKE_TMUX_CURRENT_COMMAND=claude FM_FAKE_TMUX_CAPTURE="$dir/pane.txt"
    pid=$!
    if [ "$variant" = answered ] || [ "$variant" = replaced ]; then
      wait_for_exit "$pid" 600 || { reap "$pid"; fail "$variant: ambiguous queued notice did not wake the primary"; }
      [ -s "$dir/out" ] && [ -s "$state/.wake-queue" ] || fail "$variant: ambiguous notice was lost"
      continue
    fi
    wait_poll_cycle "$state" "$pid" || { reap "$pid"; fail "$variant: informational turn woke the primary"; }
    reap "$pid"
    [ ! -s "$dir/out" ] || fail "$variant: informational turn woke the primary"
    if [ "$variant" != answered ] && [ "$variant" != replaced ]; then
      [ ! -s "$state/.wake-queue" ] || fail "$variant: informational turn queued a wake"
    fi
  done
  pass 'unproved new turns stay quiet and ambiguous queued notices remain actionable'
}

test_status_queued_during_check_wakes_before_the_next_check() (
  local dir state out pid='' started rc=0 task
  dir=$(make_case status-between-checks); state="$dir/state"; out="$dir/watch.out"
  mkdir -p "$dir/config" "$dir/data"
  printf 'tmux\n' > "$dir/config/backend"
  fm_test_tasks_toml "$dir/.tasks.toml" || fail 'cannot configure task fixture'
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$dir/data/backlog.md"
  export FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config"
  cat > "$state/a-first.check.sh" <<'CHECK'
#!/usr/bin/env bash
printf '1\n' > "$FM_STATE_OVERRIDE/first-started"
while [ ! -f "$FM_STATE_OVERRIDE/first-release" ]; do sleep 0.2; done
: > "$FM_STATE_OVERRIDE/first-finished"
CHECK
  cat > "$state/z-next.check.sh" <<'CHECK'
#!/usr/bin/env bash
printf '1\n' > "$FM_STATE_OVERRIDE/second-started"
CHECK
  for task in a-first z-next; do
    chmod 0700 "$state/$task.check.sh"
    "$ROOT/bin/fm-check-register.sh" "$task" >/dev/null || fail 'could not register custom check'
  done
  trap ': > "$state/first-release"; [ -z "$pid" ] || reap "$pid"' EXIT
  watch_bg "$state" "$dir/fakebin" "$out" env FM_CHECK_INTERVAL=1 FM_CHECK_TIMEOUT=120
  pid=$!
  wait_numeric_file "$state/first-started" 1200 || fail "first check did not start: $(cat "$out")"
  wait_poll_cycle "$state" "$pid" 600 || fail 'a blocked check prevented completion of a watcher poll'
  started=$(date +%s)
  "$ROOT/bin/fm-task-status.sh" urgent needs-decision 'choose a lane now' --key probe-during-check >/dev/null ||
    fail 'could not publish the urgent status'
  wait_for_exit "$pid" 600 || rc=$?
  [ "$rc" -ne 124 ] || fail 'timed out waiting for the urgent wake'
  pid=''
  [ "$rc" -eq 0 ] || fail "watcher exited during its check: $(cat "$out")"
  [ ! -f "$state/first-finished" ] || fail 'the urgent wake arrived after the blocked check finished'
  : > "$state/first-release"
  for _ in {1..200}; do [ ! -f "$state/first-finished" ] || break; sleep 0.1; done
  [ -f "$state/first-finished" ] || fail 'the first check did not finish after the watcher delivered'
  [ ! -e "$state/second-started" ] || fail 'the second check ran before the urgent wake'
  grep -Fq $'\tsignal\turgent.status\tneeds-decision:' "$state/.wake-queue" || fail 'the wake lost the urgent row'
  [ "$(( $(date +%s) - started ))" -lt 60 ] || fail 'delivery missed the one-minute bound'
  ack_stopped_cycle "$state" || fail 'could not acknowledge the decision delivery'

  watch_bg "$state" "$dir/fakebin" "$dir/next.out" env FM_CHECK_INTERVAL=1 FM_CHECK_TIMEOUT=120
  pid=$!
  wait_numeric_file "$state/second-started" 1200 || fail "next check was lost: $(cat "$dir/next.out")"
  wait_poll_cycle "$state" "$pid" 1200 || fail "next cycle did not finish: $(cat "$dir/next.out")"
  pass 'a blocked scheduled check leaves polls and urgent wakes running and the next check runnable'
)

status_publication_under_lock() (
  local dir state out pid='' held=0 lock
  dir=$(make_case "busy-$1")
  state="$dir/state"; out="$dir/watch.out"
  export FM_HOME="$dir" FM_STATE_OVERRIDE="$state"
  # shellcheck source=/dev/null # Use the public queue lock in this test process.
  . "$ROOT/bin/fm-wake-lib.sh"
  lock="$state/$1.lock"
  trap 'if [ "$held" = 1 ]; then fm_lock_release "$lock"; fi; [ -z "$pid" ] || reap "$pid"' EXIT
  watch_bg "$state" "$dir/fakebin" "$out"
  pid=$!
  wait_poll_cycle "$state" "$pid" || fail 'watcher did not complete its initial poll'
  fm_lock_acquire_wait "$lock" || fail "could not hold $1"
  held=1
  printf 'blocked [at=%s]: direct status while queue is held\n' "$(date +%s)" > "$state/urgent.status"
  wait_poll_cycle "$state" "$pid" || fail "$1 lock prevented the watcher from polling"
  wait_poll_cycle "$state" "$pid" || fail 'a deferred status prevented the next watcher poll'
  [ ! -s "$out" ] || fail 'watcher delivered a status before it could queue it'
  fm_lock_release "$lock" || fail "could not release $1"
  held=0
  wait_for_exit "$pid" 600 || fail 'watcher did not deliver the deferred status'
  pid=''
  grep -Fq $'\tsignal\turgent.status\t' "$FM_WAKE_QUEUE" || fail 'the deferred status row was lost'
)

test_status_waits_for_queue_lock_without_stopping_poll() {
  status_publication_under_lock .wake-queue || return 1
  status_publication_under_lock .watcher-down || return 1
  pass 'held queue and downtime locks defer status publication without stopping watcher polls'
}

test_capacity_query_preserves_admission_status() (
  local dir mode fallback expected output rc
  dir=$(make_case capacity-admission-status)
  export FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" FM_CONFIG_OVERRIDE="$dir/config"
  mkdir -p "$dir/scripts" "$dir/config" || fail 'could not set up the capacity fixture'
  # shellcheck source=/dev/null # Source the production watch without starting its poll.
  . "$WATCH"
  SCRIPT_DIR="$dir/scripts"
  # shellcheck disable=SC2034 # Read by watcher_capacity_query in the sourced watch.
  WATCHER_PID=$$
  # The source-only fixture does not acquire the watcher's singleton lock.
  # shellcheck disable=SC2329 # Called by the sourced watch.
  watcher_require_owner() { :; }
  cat > "$SCRIPT_DIR/fm-capacity.sh" <<'SH'
[ "$1" = --admit ] || exit 2
case "$FM_TEST_CAPACITY" in
  admit) printf 'admitted\n' ;;
  deny) exit 75 ;;
  terminate) kill -TERM "$$" ;;
esac
SH

  export FM_TEST_CAPACITY
  for fallback in 0 1; do
    if [ "$fallback" = 0 ] && ! command -v timeout >/dev/null && ! command -v gtimeout >/dev/null; then
      continue
    fi
    for mode in admit deny terminate; do
      output=''
      case "$mode" in
        admit) expected=0; output=admitted ;;
        deny) expected=75 ;;
        terminate) expected=143 ;;
      esac
      rc=0
      FM_TEST_CAPACITY=$mode
      FM_CHECK_FORCE_FALLBACK=$fallback watcher_capacity_query --admit || rc=$?
      [ "$rc" -eq "$expected" ] && [ "$FM_CHECK_RESULT" = "$output" ] ||
        fail "capacity $mode with Perl fallback=$fallback returned $rc, expected $expected"
    done
    pass "capacity preserves admission, denial and signal status with Perl fallback=$fallback"
  done
)

test_incremental_status_scans() (
  local dir file marker snapshot scanned expected offset ident
  dir=$(make_case incremental-status-scans)
  export FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config"
  mkdir -p "$dir/data"
  # shellcheck source=/dev/null # Source the production watch without starting its poll.
  . "$WATCH"
  : > "$dir/data/backlog.md"
  : > "$dir/data/archive.md"
  python3 "$SCRIPT_DIR/fm-watch-inputs.py" backlog-config "$dir/data" > "$STATE/.watch-backlog-source"
  printf '%s\n' "$dir/data/archive.md" >> "$STATE/.watch-backlog-source"
  watcher_backlog_probe
  [ -n "$WATCH_BACKLOG_SIG" ] || fail 'fixture has no verified backlog signature'
  printf '%s\n%s\n' "$WATCH_BACKLOG_SIG" 'archived=6' 'finished=0' 'landing=0' > "$STATE/.backlog-wait-state"
  printf 'kind=ship\n' > "$STATE/landing.meta"
  printf 'needs-decision [key=old]: archived question\n' > "$STATE/archived.status"
  printf 'needs-decision [key=old]: finished question\n' > "$STATE/finished.status"
  printf 'working: existing history\n' > "$STATE/live.status"
  file="$STATE/live.status"
  fm_wake_status_mark_current "$STATE" "$file" || fail 'cannot mark existing signal history'
  offset=$(_fm_status_file_size "$file")
  ident=$(_fm_open_decisions_file_ident "$file")
  mark_surfaced "$file" "$offset" "$ident" || fail 'cannot mark existing heartbeat history'
  marker=$(status_heartbeat_seen_marker_path "$STATE" live)
  snapshot=$(< "$marker")
  touch -t 200101010000 "$marker"

  printf 'needs-decision [key=land]: review this result\nworking: continued\n' > "$STATE/landing.status"
  for scope in waits signals; do
    scanned=$(scan_signals "$scope")
    expected=$'\t'"$STATE/landing.status"
    case "$scanned" in *"$expected") ;; *) fail 'queued/in-flight landing result did not remain eligible' ;; esac
    case "$scanned" in *archived.status*|*finished.status*|*$'\n'*) fail 'closed status entered the signal scan' ;; esac
  done
  heartbeat_scan_finds_actionable || fail 'heartbeat missed a question followed by ordinary progress'
  case "$FM_HEARTBEAT_SURFACE_ENDPOINTS" in
    "$STATE/landing.status"$'\t'*) ;;
    *) fail 'heartbeat included settled or closed statuses' ;;
  esac
  printf 'failed: arrived after the captured endpoint\n' >> "$STATE/landing.status"
  mark_all_captain_relevant_surfaced || fail 'cannot mark heartbeat snapshot'
  heartbeat_scan_finds_actionable || fail 'heartbeat lost a write made after capture'
  mark_all_captain_relevant_surfaced || fail 'cannot mark the appended result'
  heartbeat_scan_finds_actionable && fail 'already surfaced heartbeat woke again'
  [ -z "$FM_HEARTBEAT_SURFACE_ENDPOINTS" ] &&
    [ "$snapshot" = "$(< "$marker")" ] && [ "$file" -nt "$marker" ] ||
    fail 'settled history was committed again'

  printf 'reopened\n' >> "$dir/data/backlog.md"
  watcher_backlog_probe
  printf '%s\n%s\n' "$WATCH_BACKLOG_SIG" 'archived=1' 'finished=0' 'landing=0' > "$STATE/.backlog-wait-state"
  scanned=$(scan_signals)
  case "$scanned" in *"$STATE/archived.status"*$'\n'*"$STATE/landing.status") ;; *) fail "reopened status did not rejoin signals in order: $scanned" ;; esac
  scanned=$(scan_signals waits)
  case "$scanned" in
    *$'\n'*) fail "the terminal failure remained an urgent question: $scanned" ;;
    *"$STATE/archived.status") ;;
    *) fail "the reopened question missed the urgent scan: $scanned" ;;
  esac
  heartbeat_scan_finds_actionable || fail 'heartbeat missed the reopened status'
  case "$FM_HEARTBEAT_SURFACE_ENDPOINTS" in
    "$STATE/archived.status"$'\t'*) ;;
    *) fail 'reopened status did not rejoin the heartbeat' ;;
  esac

  printf 'needs-decision [key=old]: superseded\nresolved [key=old]: answered\nworking: resumed\n' > "$STATE/queue.status"
  fm_wake_append signal queue.status "needs-decision: $STATE/queue.status" || fail 'cannot queue a decision'
  for scanned in 1 2 3; do
    main_has_eligible_queued_row status && fail 'resolved decision reappeared in the queue'
  done
  printf 'needs-decision [key=new]: published after the quiet passes\n' >> "$STATE/queue.status"
  main_has_eligible_queued_row status || fail 'new decision did not invalidate prior queue classification'
  pass 'incremental status scans preserve offsets and order across close, append and reopen'
)

test_process_event_branch_grant_stays_private() {
  local dir state out marker
  dir=$(make_case process-event-branch-grant)
  state="$dir/state"
  out="$dir/watch.out"
  append_wake "$state" check procevent:reserved:1 'check: reserved' || fail "reserved append failed"
  append_wake "$state" check procevent:visible:2 'check: visible' || fail "main append failed"
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-wake-grant.sh" activate "$$" process-event || fail "branch activation failed"
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-wake-grant.sh" publish process-event 1 || fail "branch reservation failed"
  surface_once "$dir" "$out" 600 || fail "main event was not delivered"
  assert_contains "$(cat "$out")" 'procevent:visible:2' 'main event lost its identity'
  assert_not_contains "$(cat "$out")" 'procevent:reserved:1' 'main offered a reserved event'
  marker=$(FM_STATE_OVERRIDE="$state" bash -c '. "$1"; procevent_surfaced_marker "$2"' _ "$WATCH" procevent:reserved:1)
  [ ! -e "$marker" ] || fail "main marked an undelivered branch event as seen"
  pass "an event reserved by a branch stays out of the main delivery and its receipts"
}

test_process_event_delivery_cases() {
  test_process_event_branch_grant_stays_private
  test_procevent_captured_result_surfaces_proactively
  test_procevent_unacknowledged_result_redrains_until_handled
  test_procevent_handled_duplicates_stay_quiet
  test_procevent_marker_keys_are_injective
  test_procevent_pending_result_reminds_after_interval
  test_procevent_remote_handled_row_stays_quiet
  test_procevent_headlines_classify_queue_keys
  test_procevent_launch_failed_episodes_are_each_delivered
  test_procevent_surface_serializes_with_drain
  test_procevent_surface_crash_boundaries
  test_procevent_marker_failure_exits_and_replays
}

test_process_event_recovery_cases() {
  test_delivered_process_event_does_not_rewake_recovery
  test_process_event_delivery_cases
}

# CI's stock macOS Bash lane sets FM_TEST_ONLY to run just the bash-3.2
# churn-deferral regression. The rest of this file is not a 3.2 snapshot suite.
if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
  exit $?
fi

if [ -n "${FM_WATCH_TRIAGE_CASE:-}" ]; then
  case "${FM_WATCH_TRIAGE_CASE:-}" in
    procevent-reminder) test_procevent_pending_result_reminds_after_interval; exit 0 ;;
    unknown-alive) test_context_relay_progress_and_turnends_are_informational; exit 0 ;;
    '') ;;
    *) fail 'unknown focused watch-triage case' ;;
  esac
fi

case "${FM_TEST_SUITE_PART:-0}" in
  0)
    test_undeclared_worker_message_wakes
    test_undeclared_worker_message_late_transcript
    test_undeclared_worker_message_suppression
    test_status_span_actionable_classifier
    test_status_span_survives_a_later_routine_append
    test_status_span_respects_decision_closure
    test_status_span_closure_from_an_offset
    test_malformed_seen_signature_reads_the_whole_log
    test_stale_is_terminal_classifier
    test_classifier_primitives
    test_unrecognized_status_prefix_is_visible
    test_crew_is_provably_working_classifier
    test_status_is_paused_classifier
    test_crew_absorb_class_classifier
    test_crew_worktree_written_since_classifier
    test_empty_write_prune_widens_the_probe
    test_empty_write_prune_from_the_environment_widens_the_probe
    test_worktree_write_probe_is_wall_clock_bounded
    test_signal_crew_provably_working_classifier
    test_secondmate_status_routine_absorbed_routed_surfaced_classifier
    test_remote_secondmate_note_stays_with_its_recipient
    test_provably_working_signal_absorbed
    test_endpoint_loss_without_capture_wakes_once
    test_new_status_with_turnend_surfaces
    test_secondmate_turn_ended_churning_pane_absorbed
    test_working_note_without_turnend_absorbed
    test_secondmate_status_note_surfaced_despite_busy_agent
    test_secondmate_routine_progress_absorbed_then_note_surfaced
    test_secondmate_buried_block_wakes_despite_busy_agent
    test_self_announced_close_does_not_rewake_but_next_note_does
    test_self_announced_close_after_open_decisions_fold_does_not_rewake
    test_folded_worker_decision_without_home_append_still_wakes
    test_separate_self_announced_answers_after_fold_stay_quiet
    test_self_announced_close_after_fold_still_surfaces_folded_worker_failure
    test_self_announced_close_after_fold_still_surfaces_folded_secondmate_lines
    test_actionable_signal_surfaced
    test_needs_decision_signal_payload_marked_for_branch_exclusion
    test_needs_decision_reconciliation_required_still_marked
    test_captain_held_signal_payload_marked_for_branch_exclusion
    test_pending_reply_escalation_signal_payload_marked_for_branch_exclusion
    test_ordinary_blocked_signal_payload_remains_branch_eligible
    test_codex_question_reported_as_blocked
    test_routine_signal_payload_not_marked_needs_decision
    test_actionable_signal_survives_a_later_routine_append
    test_incremental_status_scans
    test_new_pause_signal_wakes
    test_endpoint_checks_share_observation_policy
    test_idle_wait_delivery_cases
    test_queued_decision_rechecks_current_state
    test_queued_result_precedes_routine_status_scan
    test_review_delivery_before_pause
    test_review_delivery_requires_focal_evidence
    test_cli_delivery_does_not_reappear_as_heartbeat
    test_raw_wait_keeps_urgency_until_delivery
    test_queued_delivery_marks_only_successful_snapshot
    test_endpoint_snapshots_commit_only_after_delivery
    test_queued_delivery_preserves_branch_owned_status
    test_endpoint_loss_stays_urgent_during_declared_wait
    test_delivered_process_event_does_not_rewake_recovery
    test_declared_waits_share_the_fleet_budget
    test_context_relay_progress_and_turnends_are_informational
    ;;
  1)
    test_owned_lifecycle_gap_is_not_endpoint_failure
    test_completed_worker_waits_for_relay_result
    test_reviewed_idle_working_worker_parks
    test_refused_close_parks_the_finished_worker
    test_refused_close_waits_for_a_changed_input
    test_standing_refusal_still_parks_the_worker
    test_parked_refused_close_still_reminds_the_primary
    test_worker_own_wait_does_not_hold_its_blocker
    test_unread_message_of_a_parked_finished_worker_reaches_the_primary
    test_low_disk_cleanup_repeats_only_after_free_space_falls
    test_lingering_processes_name_why_the_worker_stays_open
    test_actionable_wake_budget
    test_upkeep_only_summary_does_not_wake
    test_keyed_decision_signal_reads_only_the_new_span
    test_release_completion_survives_a_later_routine_append
    test_routine_appends_after_a_classified_event_stay_absorbed
    test_unreadable_status_reports_once_per_file_state
    test_permission_recovery_surfaces_preserved_status
    test_classified_terminal_stale_absorbed
    test_classified_terminal_status_with_active_run_stays_quiet
    test_nonterminal_stale_provably_working_absorbed_then_escalated
    test_wedge_escalation_marks_demand_deep_inspection_after_threshold
    test_wedge_escalation_resets_when_pane_becomes_active
    test_term_stops_a_watcher_blocked_inside_a_poll
    test_term_stops_a_watcher_whose_cleanup_marker_lock_is_held
    test_cleanup_marker_lock_bound_is_decimal_with_zero_default
    test_busy_pane_below_turn_age_bound_is_absorbed
    test_busy_pane_stable_hash_escalates_past_turn_age_bound
    test_busy_pane_changing_hash_escalates_past_turn_age_bound
    test_busy_pane_turn_end_touch_resets_age
    test_busy_pane_native_progress_resets_age
    test_busy_pane_live_transcript_resets_age
    test_busy_pane_repeated_escalation_reaches_demand_deep_inspection
    test_busy_pane_default_turn_age_bound_is_3600s
    test_busy_declared_pause_is_rechecked_not_wedge_escalated
    test_nonterminal_stale_not_working_surfaced
    test_open_captain_call_bounds_stale_churn
    test_stale_churn_without_a_captain_call_still_alarms
    test_failed_wake_append_does_not_arm_the_captain_hold_throttle
    test_reheld_captain_call_starts_its_own_resurface_window
    test_secondmate_nonpaused_stale_remains_suppressed
    test_secondmate_unpause_clears_pause_tracking
    test_nonterminal_stale_pause_transitions_reclassify_unchanged_hash
    test_declared_pause_with_authoritative_work_stays_quiet
    test_paused_authoritative_working_retires_old_wedge_timer
    test_nonterminal_stale_repairs_missing_or_corrupt_timer
    ;;
  2)
    test_resolved_durable_job_wait_parks_and_resumes
    test_wedge_escalation_deferred_while_worktree_is_written
    test_write_deferral_resurfaces_on_the_bounded_cadence
    test_secondmate_home_supervision_churn_is_not_write_evidence
    test_timer_repair_drops_a_finished_write_deferral_chain
    test_terminal_first_sight_drops_a_finished_write_deferral_chain
    test_triage_log_size_cap_accepts_spaced_wc_counts
    test_triage_log_trim_leaves_room_for_new_lines
    test_process_event_delivery_cases
    test_heartbeat_no_change_absorbed
    test_heartbeat_backstop_surfaces_unsurfaced_status
    test_heartbeat_backstop_surfaces_a_masked_status
    test_beacon_stays_fresh_while_absorbing
    test_afk_signal_records_heartbeat_endpoint
    test_afk_routine_progress_stays_quiet
    test_captain_held_never_rechecked_while_away_record_exists
    test_live_captain_held_first_sight_silenced_by_away_record
    test_backlog_hold_never_rechecked_while_away_record_exists
    test_afk_one_shot_never_hands_off_captain_held_under_away_record
    test_paused_until_near_future_is_quiet_before_the_cadence
    test_paused_bg_job_without_reference_is_rechecked_once
    test_paused_bg_job_until_timeout_resumes_after_the_job_ends
    test_completed_job_is_not_starved_by_a_later_wake
    test_completed_job_is_not_starved_by_an_early_signal
    test_status_queued_during_check_wakes_before_the_next_check
    test_status_waits_for_queue_lock_without_stopping_poll
    test_capacity_query_preserves_admission_status
    test_expired_pause_reaches_busy_worker
    test_resume_owned_waits
    test_worker_idle_episode_survives_reminders
    test_slow_pause_resume_dispatch || fail 'slow-pause dispatch regression'
    test_codex_provider_failure_wakes_without_an_idle_or_status_record
    test_completion_rotation_survives_owner_turnover
    test_worker_completion_reuses_parked_visit
    test_parked_resolution_needs_an_owner
    test_parked_action_reused_after_resolution
    test_inventory_keeps_fresh_parked_evidence
    test_inventory_survives_blocked_completion
    test_worker_completion_close_watchdog
    test_worker_completion_inherited_guard
    test_worker_completion_pass_rests_without_record_changes
    test_worker_completion_visits_changed_workers_first
    test_deferred_close_is_retried_first
    test_worker_completion_does_not_wait_for_park
    test_parked_pane_absence_is_not_asked_again
    test_superseded_park_receipt_is_retired
    test_exit_picker_stale_names_the_dialog
    test_exit_picker_wedge_keeps_climbing
    test_quoted_exit_picker_stays_ordinary_stale
    test_secondmate_exit_picker_stays_quiet
    test_closed_exit_picker_drops_saved_dialog_name
    ;;
  *) fail "invalid suite part: $FM_TEST_SUITE_PART" ;;
esac
