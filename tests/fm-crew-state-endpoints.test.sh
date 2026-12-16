#!/usr/bin/env bash
# Crew-state: live, husk, gone and unreadable local endpoints.
set -u

# shellcheck source=tests/crew-state-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/crew-state-helpers.sh"

test_unverified_codex_reports_next_step() {
  reset_fakes
  local d out
  d=$(new_case unverified-codex)
  make_repo_on_branch "$d/wt" fm/unverified
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/unverified.meta" "window=fm:fm-unverified" "worktree=$d/wt" "kind=ship" "harness=codex"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_BUSY=1
  out=$(run_crew_state "$d" unverified)
  assert_contains "$out" 'state: unknown' 'an unverified Codex launch became active or idle'
  assert_contains "$out" 'Match the recorded launch' 'missing next action for an unverified launch'
  assert_contains "$out" 'codex-unverified' 'the underlying activity verdict was lost'
  pass 'unverified Codex activity has a reason and a next step on both supported platforms'
}

test_unverified_codex_reports_next_step
if [ "${FM_TEST_ONLY:-}" = codex-verification ]; then exit 0; fi

test_no_run_busy_pane
test_no_run_overview_zero_branch_falls_through
test_no_run_launch_prompt_parked_is_not_working
test_no_run_footer_text_alone_is_not_working
test_no_run_herdr_unknown_uses_backend_capture
test_no_run_herdr_cli_failure_reads_unreachable_not_gone
test_no_run_herdr_alive_with_failed_read_stays_live
test_no_run_herdr_husk_dead_still_reads_gone
test_no_run_herdr_idle_agent_status_outranked_by_record
test_no_run_herdr_idle_agent_status_and_idle_record_stays_idle
test_no_run_idle_pane_uses_log
test_no_run_idle_pane_uses_keyed_log
test_no_run_idle_pane_paused
test_no_run_idle_pane_custom_paused_verb
test_no_run_idle_secondmate_resolved_event_not_state
test_dead_window_ignores_stale_status_log
test_gone_window_in_live_session_ignores_stale_status_log
test_no_run_tmux_unreadable_reads_unreachable_not_gone
test_dead_window_still_reports_terminal_run_step
test_dead_window_still_reports_active_run_step
test_no_timeout_uses_perl_bound

echo "all crew-state endpoints tests passed"
