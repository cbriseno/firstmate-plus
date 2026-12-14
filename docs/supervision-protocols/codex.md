Mode: Codex session-bound watcher.

Start each Firstmate exec cell with `// @exec: {"yield_time_ms": 30000}` or longer.
Match the command wait to the run.
A one-second outer wait costs extra model calls.

When this session owns supervision and away mode is inactive:
1. Run `bin/fm-wake-drain.sh` on every turn, including messages, wakes and relay startup.
   Handle the full batch and acknowledge each sequence per `WAKE_ACK_REQUIRED`.
2. Source `__FM_X_MODE_ENV__` first when Relay is active.
3. Run `bin/fm-watch-arm.sh --idle-ready` before ending the turn.
   When ready, let the session go idle.
   On wakes and relays, keep routine checks in the acknowledgement.
   Report only new deliveries, blockers or decisions for the captain, once.
   Answer direct messages normally.
   The existing session-bound watcher can submit a wake to the idle terminal, while ordinary messages use the Codex composer.
4. If readiness or delivery fails, or the supervision host owns the watcher, keep the turn open with `bin/fm-watch-checkpoint.sh --seconds "${FM_CODEX_WATCH_CHECKPOINT:-180}"`.
   Only for this interactive checkpoint, poll a yielded terminal with `write_stdin` and `yield_time_ms: 5000`, including any outer wait.
   At each return, handle queued user messages before polling again.
   On an actionable wake, drain, handle and acknowledge, then check idle readiness again when the supervision host is off.
   After a quiet checkpoint or a failed cycle, start a fresh one if idle delivery is still unavailable.

The idle wake leaves every notice durable until acknowledgement and defers delivery while the composer holds a draft.
If delivery was attempted but could not be confirmed, the next ordinary turn or relay recovers any still-pending notices through the drain.
Do not background a watcher from the conversational shell or start a second owner.
For an authorized local landing, check the actual checkout and reviewed delivery first, then use the merge gate's `--expect-head` form. If host access is required, present the project, task, reviewed commit, applicable captain instruction and expected effects to the harness. Record a refusal once with the condition for resuming. Resume on evidence that condition changed, and continue independent work.
If the session must end without a verified successor, report the supervision gap and the next action.
