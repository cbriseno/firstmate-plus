# Watcher continuity

This document explains how Firstmate keeps the watcher re-armed after a wake, how wakes are ordered and acknowledged, and which tests and live evidence cover that contract.
Read it when debugging a supervision gap or changing a harness's re-arm path.

One actionable reason closes one watcher cycle.
Once session startup acquires the home lock, it starts a session-bound arm loop before the other startup work.
The loop keeps the watcher running across closes and yields to the away daemon while that posture is active.
Harness adapters remain responsible for delivering wakes, including by attaching to a cycle started by the session.
In this document, an arm is one run of `bin/fm-watch-arm.sh`, which starts a watcher cycle or attaches to one and returns the cycle's reason.

| Topic | Section |
| --- | --- |
| Which component re-arms the watcher on each harness | [Ownership](#ownership) |
| What happens between an actionable close and the wake reaching the model | [Actionable wake ordering](#actionable-wake-ordering) |
| How a watcher-downtime episode is announced and retired | [Recovery episode acknowledgement](#recovery-episode-acknowledgement) |
| How each actor consumes the wake queue | [Per-actor acknowledgement](#per-actor-acknowledgement) |
| What `bin/fm-watch-arm.sh` guarantees about each cycle | [Arm-layer cycle contract](#arm-layer-cycle-contract) |
| Which test suites pin these contracts | [Regression coverage](#regression-coverage) |
| What is not guaranteed, and where live evidence lives | [Active limits and verification](#active-limits-and-verification) |

## Ownership

On Pi, and Claude primaries, one component owns re-arming the watcher.
Codex keep their own protocols; see [Manual recovery and other harnesses](#manual-recovery-and-other-harnesses).

| Harness | Re-arm owner |
| --- | --- |
| Claude | `.claude/settings.json` Stop `asyncRewake` hook (`bin/fm-claude-stop-autoarm.sh`) |

On a non-Pi primary, a home that runs the supervision host also changes what the owner runs; see [Supervision host](#supervision-host).

### Claude Stop hook

Claude's `.claude/settings.json` Stop `asyncRewake` hook (`bin/fm-claude-stop-autoarm.sh`) owns routine tokenless re-arm.
Expected hook termination during the current client's context handoff closes its generation without a failure rewake, leaving queued work and stored outcomes for normal startup.
The read-only intent check is `fm_supervision_relay_handoff` in [fm-supervision-lib.sh](../bin/fm-supervision-lib.sh); it consumes the external relay owner's existing ticket and ready marker and performs no relay or session operation.
Outside a verified handoff, interruption retains the ordinary durable failure path.
An empty recovery is absorbed only after `fm_supervision_main_clear` checks the existing outcome and inbox owners, so an empty queue cannot hide an undelivered result.
Do not run the hook as a manual arm from a tool turn: a short-lived tool process cannot own its park; its header and help own the invocation contract.
The hook fires on every Stop.
On each Stop, an eligible primary with supervision need or a live continuity owner admits one home-scoped owner, which foregrounds `bin/fm-watch-arm.sh` inside the hook-owned process tree.
While the session's continuity owner is live, that arm attaches to the watcher the owner starts rather than starting one in the hook's tree, which would end with the hook.
If a session exits mid-cycle and leaves an orphaned Stop hook, the replacement session's first eligible Stop supersedes its claim, attaches to the running watcher through `bin/fm-watch-arm.sh`, and delivers the cycle's close.
[`turnend-guard.md`](turnend-guard.md#auto-arm-generation-claim) owns the open-claim definition.
The [auto-arm header](../bin/fm-claude-stop-autoarm.sh) owns eligibility for the exit-2 wake, including supervision-host hand-backs.

A turn that ends on an API error, such as a rate limit, overload, authentication or billing failure, fires Claude's `StopFailure` instead of `Stop`.
Claude ignores that event's exit code and output and gives it no decision control, so no hook can re-arm or rewake from it, and Firstmate registers none for the primary.
After such a turn the pane shows the API error and stays idle.
The session's arm loop continues recording wakes, and the durable queue keeps them available for the next handling turn.

Claude's background Bash completion can submit a new prompt after a wake command has finished.
The [completion check](../bin/fm-claude-wake-completion.py) consumes verified quiet completions before the prompt handler records a turn.
The wake queue and its acknowledgement receipts remain the owners of pending work and recovery.

### Claude session-lock ownership

The hook handles the session lock as follows:

- A numeric session-lock owner that fails the shared `fm_harness_pid_alive` predicate is reclaimed through `bin/fm-lock.sh` before auto-arm state changes.
- A live owner the session does not own, an absent lock, or a malformed lock keeps the competing hook inert.

Whether the session owns that lock is the shared `fm_session_lock_owned_by_self` verdict in `bin/fm-session-lock-lib.sh`.
That verdict accepts either of two cases:

- A recorded pid inside the current harness ancestry.
- A live lock recorded under this same trusted Claude session id.

With that verdict, a background session keeps arming after its transient helper chain is recycled.
[`turnend-guard.md`](turnend-guard.md#guard-predicates) owns the Claude guard's behavior when that live owner is genuinely another session.
The stale-owner claim occurs only after the existing AFK and supervision-need gates pass.

### Claude arm failures

After each non-actionable arm close, the hook rechecks the identity-matched watcher lock and fresh beacon before retrying a bounded number of times.
The beacon is `state/.last-watcher-beat`, which only the watcher process touches.

- A cycle-end failure is benign when that live-watcher predicate is true.
  In that case the hook suppresses the arm output and continues silently.
- Only an exhausted failure with no verified watcher commits one last-resort notice for the continuous failure episode.
- A refused notice commit stays silent for a later retry.
- After a successful notice, later Stop cycles exit 2 without repeating it until the turn-end guard consumes the attended fail-open.

The Claude turn-end guard owns that notice commit contract, the monotonic failure progression, one-time attended fail-open, post-alarm continuation suppression, and positive recovery reset described in [`turnend-guard.md`](turnend-guard.md#harness-integrations).

### Supervision host

On a non-Pi primary, a home that runs the supervision host runs `bin/fm-supervision-host.sh` in place of the arm its re-arm owner would start.
The host owns successive watcher cycles through the same arm.
[supervision-host.md](supervision-host.md#failure-direction) owns the hand-back's downtime restoration, including when the successor already exited; the arm's recovery and acknowledgement contracts below still apply.

## Actionable wake ordering

This section covers what each re-arm owner does between an actionable close and the wake reaching the model.

### Readiness timeout and retry

The adapter waits at most one readiness timeout per attempt.
If the successor is not ready in that time, the adapter sends TERM and waits a bounded retirement confirmation before the next lock-verified exponential retry.

If the unready arm does not retire within that bound, the adapter keeps ownership, starts no overlapping retry, and delivers the typed fallback immediately.
When that retained arm later closes, its actual close is classified as a new supervised event without replaying the earlier fallback.
After the configured retry bound is exhausted, the adapter delivers the original wake with a typed continuity-restoration failure, even if every successor arm hung without reporting readiness.

This is deliberate Option B ordering.
Whenever restoration succeeds, the fleet is protected before the model handles the wake.
When restoration does not succeed, the model is never left blind.

### Claude handling successor

Claude's Stop hook also starts one handling successor before notification.
After an actionable foreground close, including an attached peer cycle that ended, the hook:

1. Launches `bin/fm-watch-arm.sh` with the closed arm's pid as `FM_WATCH_PREDECESSOR_ARM_PID`.
2. Waits for that arm's one status line.
3. Only then exits 2 with the wake.

A child of the hook cannot outlive its exit-2 rewake.
So that successor is the one deliberate detached launch in the continuity path:

- It runs under nohup.
- Its stdio is away from the hook's pipes.
- It has its own process group.

This is the shape `bin/fm-startup-network.sh` uses, and [`verification/supervision.md`](verification/supervision.md#detached-session-open-workers-survive-the-hook) verified that it survives the hook.

The next Stop's foreground arm attaches to that live cycle.
A successor that confirms no live watcher adds one line to the rewake banner and never withholds the wake.
The next Stop then re-arms as before.

### Durable queue and turn-end backstop

Every watcher delivery checks whether the queued event still requires action.
Answered decisions and declared waits remain recorded without opening an individual model turn.
An ordinary elapsed endpoint timer follows the stale-pane observation rule. A confirmed live endpoint whose enriched wedge reaches its threshold is escalated; endpoint loss, undelivered instructions and explicit native input also retain immediate delivery. Completed workers remain silent.
Ordinary completion events stay queued until the same fleet-wide hourly deadline as informational summaries, owned by `bin/fm-push-transition-lib.sh`.
Open decisions and primary actions are eligible immediately, including while a worker is waiting on its own work.
A captain-ordered task pause or an applicable fleet pause holds its primary actions until the pause clears.
The watcher offers due rows before the ordinary supervision sweeps, and the receiver checks the row again before presenting it.

The continuity watcher remembers the last eligible queued row it surfaced.
When Claude or Codex has stopped and a native Stop owner cannot deliver the close, the watcher can ring the same primary terminal once for the pending batch.
The target must still own the home and its composer must be empty or contain the exact pending wake text.
The turn hooks record when that same session starts and stops.
The ring opens a handling turn, which drains and acknowledges the existing queue.
Successful primary delivery starts the next shared interval; open blockers, failures, direct human messages, native input and operational errors bypass it.
`tests/fm-watch-triage.test.sh` exercises paused and active fleet-hours, durable deferred actions, real acknowledgement and urgent failures.
Watcher downtime alone does not create an action when supervision has resumed and no actionable row remains.

The durable wake queue preserves actionable events between a watcher close and the next drain.
The bounded turn-end guard enforces recovery at Stop when no watcher is live and no open generation claim is still deciding.
So a finished, hung, or identity-mismatched claim cannot suppress that recovery ([`turnend-guard.md`](turnend-guard.md#harness-integrations) owns that boundary).

The recovery-episode contract below owns once-per-generation announcement.
A handling successor does not re-announce the predecessor-delivered wake while its handling handoff remains open.
It enters its poll loop immediately and keeps scanning signals, stale panes, and checks.
An external durable append still republishes that episode as pending downtime, so the successor surfaces it whether the prior handling turn is still running or has acknowledged its rows.
The append numbers past every queued row, so a lost or malformed sequence counter cannot let an outstanding acknowledgement consume it.
Once those rows are acknowledged, a later append that repeats one byte for byte still opens a new recovery generation, which the successor recovers.
Notification never consumes rows; sequence-bound, per-actor acknowledgement remains the owner of consumption.
After the supervision host finishes a handled turn, it settles the successor handoff under the durable-queue and recovery-marker locks.
Any row left for main then becomes a recoverable downtime episode, including one appended after the predecessor closed but before the successor initialized or the host confirmed its handoff.
The successor closes once with the recovery wake only while that row is still queued and actionable; this is how a captain inbox note reaches main during handling-successor startup or while the host is parked on the handled wake's successor.
When the host instead hands the accepted close back to main and leaves that successor running, it republishes the episode as announced downtime, because the close it hands back is that episode's delivery; the successor therefore does not announce it again, while a later durable append still opens a pending episode it recovers.

### Worker completion and cleanup pressure

Worker observations can stay current while an automatic close is stuck.
The watcher reports a stalled completion pass independently and bounds each automatic close to five minutes by default.
The [watcher](../bin/fm-watch.sh) delegates each close to `fm-watch-close.py`, which keeps exclusive access through watcher turnover and retirement of its own cleanup group.
An interrupted close leaves the next owner responsible for rechecking the task, its checkout and pending input.
If the child stops, the supervisor retires its isolated group and records the interruption without waiting out the full deadline.
When a launch needs a free copy, the task-set owner cannot start another preserving close after spending its automatic close budget. It returns to ordinary capacity retry. A close already in progress keeps its protection.

The maintenance pass also checks for older cleanup shells that predate this protection.
The [pressure check](../bin/fm-cleanup-pressure.py) uses repeated CPU samples, the operating system's process identity, the installed script and the working directory.
The CPU check ignores idle, young, changing and already stopped processes.
It can interrupt an identified cleanup owner or orphan, and can suspend a confirmed spinning shell when safe retirement is uncertain.
It never clears a lock or removes a working copy.
The latest intervention is recorded in `state/.cleanup-pressure.json` with process IDs, outcome and the last known stage.
An unknown stage can occur with a shell that predates progress reporting.
The ordinary watcher can retry only after ownership is available.

An older completion pass can outlive its watcher with a stopped teardown still holding up the pass.
Recovery requires a different live watcher, matching stall and lock records, expired progress, an orphaned pass and a single chain of same-user shells ending at the installed teardown with no children.
The maintenance check compares kernel birth identities and the open script and directory repeatedly, then takes the same exclusive guard as current closes.
Only the still-stopped leaf can be killed, without resuming it. Its caller must reap it and release ownership normally.
Ambiguous processes and locks remain untouched. A recovery request appears in the pressure record as `stopped-close`.

### Manual recovery and other harnesses

- The model no longer re-arms after ordinary wakes.
- No PreToolUse hook denies fleet commands based on watcher status.
- A genuine auto-arm failure describes the automatic mechanism as broken and never directs a routine manual background arm.
- Terminal arm-output classification (`started`, `attached`, or `FAILED`) remains defense in depth for the manual recovery path.
- The [Codex supervision protocol](supervision-protocols/codex.md) uses the session-bound watcher for idle delivery with bounded checkpoints as fallback.

No adapter starts a replacement with a fire-and-forget shell `&` from a model command.
The Claude hook's detached handling successor is launched by the hook itself, which waits for the successor's status line before it exits.

The turn-end guard remains the final backstop rather than the normal continuity mechanism.
In its `--claude` mode it cooperates with the auto-arm.

## Recovery episode acknowledgement

A recovery episode is one generation of the `state/.watcher-down` marker.
It is retired only by the generation-bound acknowledgement the drain prints as `WAKE_ACK_REQUIRED`.
The away return brief treats a still-open handling episode as a wake in progress, not watcher downtime; an open downtime episode remains a gap.

### Announcement

An unacknowledged downtime generation is announced at most once.
The first recovery marks that generation announced, and later empty-queue arms leave it announced until durable work or interrupted handling makes recovery pending again.
A non-successor watcher start checks the durable queue and recovery marker under their locks.
An announced downtime episode stays announced for every unchanged pending row, including decisions, terminal outcomes, and unread notes.
An announced handling episode may reopen to recover an interrupted handling turn; a watcher restart alone never reopens announced downtime.
After stopping an unfinished host turn's recorded processes, its owner can open a fresh recovery generation for a consumed downtime close before removing the turn checkpoint.
If a durable row arrived after the announcement, the arm opens a fresh pending downtime generation so buried work still resurfaces once.
A Codex foreground checkpoint skips the announced-episode reopen transition, so an already-announced generation stays announced while the checkpoint continues its bounded supervision.
Its ordinary arm check still announces a never-announced generation, including one made pending by a durable queue append during the checkpoint.

### Generation reuse

An ordinary watcher close attempts to publish downtime, and every durable queue append publishes it.
A watcher closing to resurface the recovery it found at its start preserves the existing marker instead, while a handling successor resurfacing a later row publishes downtime like any close.
A foreground checkpoint that reaches its bound with nothing delivered also preserves the existing marker, because that close is the protocol working: durable appends still publish their own recovery, and a status line that lands between checkpoints is found by the next checkpoint's scan.
A stop before the bound publishes downtime like any close.
If EXIT cleanup cannot acquire the downtime-marker lock within its bound, it retains the stale singleton for the next arm to publish the missing downtime before clearing that lock (see [Grace, beacon, and stop signals](#grace-beacon-and-stop-signals)).
A downtime republication of a pending episode reuses its generation.
A watcher close leaves an announced downtime episode announced, while a successful durable append opens a fresh pending generation so a live watcher can recover the new work.
An announced handling episode becomes pending downtime on the same generation because its handling turn may have been interrupted.
That handling republication gives a successor exactly one recovery presentation without orphaning the acknowledgement already printed for that generation.
A watcher stopped so an arm can take its cycle over (`bin/fm-watch-arm.sh --take-over`) publishes downtime like any close, but the taking arm restores an acknowledged episode that stop reopened only when the taken-over arm's cycle-ledger row for that exact arm and watcher records the watcher ending by the take-over's TERM and no wake was appended in between.
The taking arm waits within a short bound for that row; a missing row or any other signal leaves downtime for the fresh cycle's ordinary recovery wake, while take-over still proceeds.
Any other episode is left for the next cycle's arm check.

### What an acknowledgement retires

An acknowledgement carries two separable facts:

- Queue-row consumption is bound to the individual `--ack` sequence (further scoped per actor - see "Per-actor acknowledgement" below).
- Only retiring the episode is bound to `--recovery-generation`.

A generation mismatch therefore does not block consumption of that row.
It is a non-fatal result that names its own remedy: re-drain, then acknowledge the newer episode.

The acknowledgement retires the marker only when no rows remain after sequence-bound consumption.
A concurrently appended wake has a higher sequence, remains queued, and keeps the episode pending for presentation.
Consequently, a watcher close during handling republishes the same generation as pending and forces one recovery turn even when no queue row remains, while the outstanding generation-bound acknowledgement stays valid.
An acknowledged episode does not freeze the generation, because the next downtime after it opens an episode of its own.

## Focus and status inspection

Operator pauses and deferred worker assignments hold their notices in the
durable queue. Resuming an assignment makes its pending evidence eligible
again. An ordinary pane redraw adds no new action when a current launch
has already reported a verified wait. Lost endpoints, failed turns and
new instructions still require attention. A timer or inventory sample
never authorizes a control operation on the worker.

A native primary receives the active status appendix on startup and
context refresh. A later drain by the same live owner abbreviates an
unchanged appendix. Unread notes still have their own presentation cursor.
Deferred records remain outside that cursor until presented.

- Use `bin/fm-wake-drain.sh --full` to inspect the complete status appendix.
  Native delivery still owns the queue and its receipts.
- Use `FM_SESSION_START_FULL=1 bin/fm-session-start.sh --reemit` when a
  full inventory of parked records is needed. An incomplete park, changed
  registration or new inbox item stays visible in the ordinary inventory.

## Per-actor acknowledgement

`bin/fm-wake-drain.sh` consumes the queue per actor, not per whole-queue cutoff.
It uses the `fm_lease_actor` identity owned by `bin/fm-lease-lib.sh`.
The Pi branch extension injects its branch actor into its own bash tool calls.

### Claiming rows

Every presented row is claimed to exactly one actor under the durable queue lock.

- Main records its presented set in `state/.main-eligible-rows`.
- A branch grant is published through `bin/fm-wake-grant.sh` under that same lock in `state/.branch-eligible-rows`.
  The grant is bound to the live branch process and extension generation recorded in `state/.branch-eligible-owner`.
  Publication is refused if main already claimed any requested row.
- A main drain validates that owner evidence under the queue lock and reclaims the grant when its process is gone or its identity no longer matches.
- A main drain claims every currently unclaimed row and excludes an active branch grant from both presentation and acknowledgement.

### Presenting one authorized row

When host review allows only one row of a mixed queue, main can use the explicit row scope in [`bin/fm-wake-drain.sh`](../bin/fm-wake-drain.sh).
During local operation, every drain, including session startup, presents the local rows as usual and leaves remote-reply notices queued until the marker is removed.
The caller supplies its known sequence, kind and key, and binds the operation to the returned fingerprint of that row and queue.
This is an exact selection of an operator-authorized identity, so host review still applies.
The targeted presentation emits the stored row, including any captured status, and leaves global status and outcome sections for ordinary drains.
It requires an unambiguous match outside any live branch grant and respects the selected row's ordinary pause and retirement checks.
The bounded output must succeed before the drain claims the row and records the scope, fingerprint and generation for its acknowledgement.
The scoped acknowledgement validates that receipt and the current row under the queue lock, then copies all other queue bytes unchanged.
Remaining rows retain their pending recovery episode and ordinary presentation path.
Only an ordinary drain supplies transfer-drain proof for a successor.

### Lock deadlines during presentation

An ordinary presentation drain bounds both its initial queue-lock acquire and its later status-presentation-lock acquire at the deadline owned by the script header.

| Lock with a live holder | Drain result |
| --- | --- |
| Initial queue lock | One PID-naming advisory, and the whole drain is skipped before any claim or mutation. |
| Status-presentation lock | One such advisory after raw wake presentation, and status annotations, sections, and cursors are left retriable on the next drain. |

Acknowledgement invocations and every other mutation-critical queue-lock acquire retain blocking semantics, so acknowledgement atomicity is unchanged.

### Guard counts for branch-held rows

Because the main drain's exclusion makes branch-granted rows invisible to main, `bin/fm-guard.sh`'s queued-wake warning counts only the rows the calling actor can itself present or retire.
So an actor is never sent to a drain that provably has nothing for it.
`bin/fm-wake-lib.sh` owns that per-actor count (`fm_wake_actor_pending_count`) alongside the grant row-list and owner-record reads that the drain and `bin/fm-wake-grant.sh` share.

A row a live grant reserves is therefore never counted as drainable for main.
Rather than going silent about a visibly non-empty queue, the guard prints a distinct advisory.
That advisory names the live supervision branch as the holder and says not to drain those rows from here.

The branch actor's queued-wake output stays suppressed in every case.
A main drain with nothing of its own left, and a live grant still holding the queue, says so in one bounded line instead of exiting silently.

### Structurally unusable rows

A row that lost the five appended fields or its numeric sequence can never be claimed, presented, or named by an `--ack` sequence.
A main drain retires such a row under the queue lock.
It also retires already-obsolete legacy brief notices before presentation; those notices are not current work.
It reports how many it removed, together with those rows verbatim, bounded to the first 20 and a count of the rest, because the queue was their only durable record.
A branch drain never retires them, because a grant can only name sequences that were structurally valid when it was published.

A retirement that cannot be read or written is reported and never fails the drain.
The rows that remain usable are still presented with their acknowledgement command, and the unusable ones stay queued for a later drain to retire.
Failing the whole drain would strand the usable rows too.

### Individual acknowledgements

A queue row has tab-separated epoch, sequence, kind, key and payload fields, with an optional sixth field containing the captured status text.
Each valid queued row is presented on one line with its sequence and complete payload.
A new status signal stores its unclassified status lines when queued and presents them on the same line, including on replay.
If no unclassified lines are available, it stores the available status history.
A legacy signal without stored history uses the available current status history instead, which is not necessarily the event that triggered it.
After handling it, the actor acknowledges that individual sequence with the generation printed at the end of the drain.
Native receipts and the manual drain record the first complete presentation and the later acknowledgement as separate diagnostic events, joined by the anonymized home and row identity.
Claude supplies the timestamp from the authenticated transcript event, Codex supplies the time it first verifies the complete input through its receiver, and the fallback supplies the time its command writes the output.
The first presentation and observed eligibility stay in `.wake-presented` while the row is queued, so a replay or actor change does not restart the presentation clock.
A newly queued due row starts its eligibility clock at enqueue, and an observed hold starts a new interval when a consumer observes that the row is due.
Older rows without eligibility evidence keep their total age and an unknown eligibility time.
The attention budget uses the first-presentation window and shows the eligible wait, total age, receipt source and overdue pending rows with a known eligibility time.
Historical measurements taken from enqueue remain readable and are identified in the budget's detail.
Only that actor's claimed row with the exact sequence is removed; a row arriving after presentation is not claimed by acknowledgement.
A consumer can guess or extract a sequence, and a legacy signal whose status file is unavailable cannot recover its missing text.

The two-hour integration check verifies the next ship at selection and again before presenting a queued notice.
A completed park with a pending `needs-decision` waits for that decision key, including after the opening line rotates out of the status log.
A matching resolution or resumption clears that wait.
If the decision transfers to reviewed captain calls, their active holds govern it.
A stop in progress, a separate decision or a checkpoint from another launch cannot silence an actionable delivery.
Use an explicit `blocked-by` dependency for a shared approval so that a temporary branch hold can expire without releasing the dependent delivery.
The queue keeps a held notice under its original sequence and admits notices for other tasks and host test capacity independently.

Every settled branch prompt releases any residual grant.
An omitted or failed acknowledgement leaves the durable row available to a later main drain.
A successful acknowledgement has already removed it.

If a branch offer loses the claim race to main, it rejects its settlement so the watcher retains the actionable close until Pi accepts its main follow-up.

### Branch eligibility and check rows

[`supervision-branch.md`](supervision-branch.md#components-and-their-owners) owns branch eligibility, mixed-queue dispatch, the pre-drain recheck, and heartbeat's all-or-nothing rule.

While attended, a check-kind row is main-owned, including a heartbeat review.
So it is never part of a branch claim and never defers one.
Main is woken for it on that check's own triggering close.
Under the away-posture record the exclusion lifts and a check row is offered to and claimed by the branch like every other actionable row.

`fm-wake-drain.sh` never reclassifies a row itself.
It filters the queue to the current actor's opaque claim, presents every row in that actor-local view, and acknowledges only the named row.
A missing or empty branch snapshot is refused loudly rather than read as "nothing eligible", because reaching the drain without the non-empty handoff promised by the extension is a wiring bug.
A branch acknowledgement retires the check-row receipts - inactive-outcome, inactive-reconcile notice, and secondmate stall - of exactly the granted sequences it consumes, so a branch-consumed check is never re-queued by its producer.
Attended, a grant names no check row and each scan finds nothing.

### Per-actor regression tests

`tests/fm-wake-queue.test.sh`'s mixed-queue actor, stale-acknowledgement remedy, and presentation-deadline tests drive the real scripts and check that:

- Branch acknowledgement cannot swallow a main row.
- A concurrent main turn cannot present or acknowledge an active branch grant.
- A no-op stale acknowledgement names the current presented wake's exact command.
- Live-holder presentation contention stays bounded and retriable.
- Acknowledgement locking remains blocking.

The same suite pins the counted-equals-presentable invariant against `bin/fm-guard.sh` and `bin/fm-wake-drain.sh` together:

- A branch-held row raises the held advisory rather than the ordinary queued-wake warning for main.
- That row is presented with its acknowledgement command - with the ordinary warning restored - as soon as the grant clears.
- Structurally unusable rows are retired by main alone while every remaining row stays presentable and acknowledgeable.

Branch acknowledgement retiring the check-row receipts of exactly its granted sequences is pinned by `tests/fm-wake-queue.test.sh` for the secondmate stall receipt and by `tests/fm-inactive-reconcile.test.sh` for the inactive-outcome receipt.


## Arm-layer cycle contract

A single watcher arm reports an actionable close or a typed failure.

### How an arm resolves a close

| Child return | What the arm does |
| --- | --- |
| Actionable output | Returns that reason normally. |
| Zero/empty | Rechecks the home lock and beacon, attaches to a verified healthy successor when one exists, or resolves the close against the watcher's bounded terminal-delivery ledger. |

An attached arm resolves the closed cycle against the delivery ledger even if a healthy successor already holds the lock.
An attached arm follows a verified successor when the preceding cycle delivered no reason.

### Terminal-delivery ledger

Before releasing its singleton lock after printing an actionable reason, the watcher records that reason with its PID and process identity in `state/.watch-deliveries.log`.
A matching PID and identity lets an attached arm report the delivered reason and exit zero, even after its durable wake was handled and acknowledged.
An unrelated queue producer or a recycled PID cannot satisfy the match.
Only a cycle with no matching delivery record emits `watcher: FAILED - cycle ended without an actionable reason` and exits nonzero.

### Cycle exit log

The arm layer appends one tab-separated record per observed cycle to `state/.watch-cycle-exits.log`.
Each record includes:

- Arm and watcher PIDs.
- Start and end timestamps.
- Exit code and signal.
- Classified reason.
- Beacon age.
- Lock identity before and after close.
- Successor disposition.

The file is size-capped through `FM_WATCH_CYCLE_LOG_MAX_BYTES` and `FM_WATCH_CYCLE_LOG_KEEP_LINES`.
`state/.watch-triage.log` remains only the watcher's bounded absorbed-wake debug log and carries no lifecycle semantics.

### Grace, beacon, and stop signals

The default 300-second grace is unchanged.
Only the watcher process touches `state/.last-watcher-beat`.
The singleton refreshes the beacon as a poll completes work units.
Ready-work admission, declared obligations, secondmate probes and scheduled checks run in per-home producers, so the singleton can deliver queued notices while those reads are in flight.
The queue retains ownership of publication and recovery across watcher re-arms.
No helper process can make a wedged watcher appear healthy.
An arm whose own script path sits under a disposable no-mistakes validation checkout (`.no-mistakes/worktrees/`) refuses with the typed failure line before touching any state, because a watcher started there outlives the validation step and keeps writing the real home's state from a checkout about to be deleted.
Once per poll the watcher checks that its home, its state directory, and its own code root still exist, and exits with a logged reason when one is gone, scoped to itself alone, so a torn-down temporary home or a discarded checkout never leaves an orphan watcher behind.
The arm applies the same rule to its own ground: when its script, its state directory, or an `FM_HOME` that existed at start disappears, it fails with `watcher: FAILED - arm ground removed: <path> no longer exists` instead of polling on; the `bin/fm-watch-arm.sh` header owns the timing bound.
The watcher uses bash's native fatal handling for HUP and TERM, including during a blocked check or a blocked `fm_backend_capture` pane read, so both run its EXIT cleanup and stop that read.
`watcher_stop_signals` in `bin/fm-watch.sh` owns the signal-handling rationale.
The EXIT cleanup bounds its wait for `state/.watcher-down.lock` while persisting recovery state with `FM_WATCHER_CLEANUP_LOCK_BOUND` (default 2 seconds).
Only positive decimal integers are accepted, including leading-zero forms such as `08`; empty, non-numeric, and zero values (including `00`) fall back to 2 seconds.
A live foreign holder therefore cannot strand a TERM'd watcher in this marker-lock wait: on timeout the recovery transition fails without releasing the singleton, leaving dead-pid stale evidence for the next arm to republish and clear.

## Regression coverage

### Arm, recovery, triage, and lock suites

`tests/fm-watch-arm.test.sh` covers:

- Durable queue replay.
- Real remote parent-replies ingestion into the authoritative status log.
- Decision-only OPEN DECISIONS recovery.
- Interrupted handling replay.
- Generation-bound acknowledgement.
- A persistent live successor after recovery.
- An idle live Lavish source that stays quiet until its real result wakes promptly.
- An append that reopens an announced empty recovery.
- An external append beside a handling successor's inherited rows that surfaces both before and after the prior handling turn acknowledges its rows, including after a lost or malformed sequence counter and when the new row repeats an acknowledged inherited row byte for byte.
- A watcher close inside the handling window that must leave the printed acknowledgement valid.
- A re-arm whose recovery cycle is slowed after confirmation and must still surface rather than read as a watcher that stayed live.
- The self-healing moved-generation acknowledgement that consumes its handled rows and names its remedy.
- The already-acknowledged confirmation no-op for a matching generation, with its mismatched-generation, dead-pid, and lock-mismatch rejections preserved.
- The manual-restart generation churn that makes a confirmation for the churned generation report a mismatch, which an arm check without a reopen leaves in place.
- A take-over that stays quiet after a confirmed TERM, still surfaces queued work and self-exit downtime, and attaches without stopping a cycle the named arm does not own.
- The disposable-checkout arm refusal.
- The home-gone and state-gone watcher exits.
- The test reaper that stops a watcher armed for a temporary home.

`tests/fm-watch-recovery-loop.test.sh` covers:

- The once-per-generation announcement bound with the real Pi extension against a refused handling handshake.
- A handling successor that must surface a real crew event instead of going blind.
- A handling successor that resurfaces a row appended between its predecessor's close and its own startup handoff.

`tests/fm-watch-triage.test.sh` proves TERM stops a watcher blocked inside a poll's pane capture and still releases its lock and records an acknowledgeable stop.
It also exercises a single TERM with a live foreign downtime-marker lock holder, retained stale singleton and subsequent arm-style recovery, including decimal `08` and zero `00` cleanup bounds.
It checks that a newly appended keyed decision is classified without rereading earlier status bytes, so signal handling can return to the watcher's beacon refresh even when the status history is long.
`tests/fm-wake-queue.test.sh` proves TERM likewise stops a watcher blocked in the drain-ring idle check's pane capture.

`tests/fm-watcher-lock.test.sh` covers:

- Verified-successor attach.
- Recovery publication before stale-lock removal.
- The typed self-eviction failure.
- Bounded and successor-linked lifecycle rows.
- A SIGSTOP counterfactual that distinguishes a live PID from a stale beacon before classifying termination.

### Claude auto-arm and turn-end guard

`tests/fm-subagent-pretool-check.test.sh` proves Claude retains only the non-status Bash seatbelts.

`tests/fm-claude-stop-autoarm.test.sh` covers:

- The auto-arm's scope.
- Stale and live session owners.
- Unchanged AFK and need boundaries.
- Single-flight.
- Supersession of a dead session's orphaned claim by the replacement session's first Stop, including a resumed session that carries the dead one's conversation id, and a claim with no readable session lock.
- A recycled background bridge keeping its live claim on the trusted session id pinned to the lock holder's recorded pid-identity.
- Bounded failure retries.
- Benign live-watcher cycle ends.
- One-notice failure episodes.
- Exit-2 translation.
- The handling successor an ended attached cycle starts with the closed arm as its predecessor and that outlives the rewake.
- An unconfirmed successor reported in the banner without withholding the wake.
- Host-timeout HUP/TERM/INT translation into the same durable failure handoff.

It also covers generation-claim single-flight, stuck-claim supersession, superseded-owner silence, notice-marker refusal and retry, ownership-atomic episode reset, and the legacy upgrade shim.
[`turnend-guard.md`](turnend-guard.md) owns those behavior contracts.

`FM_CLAUDE_LIVE_E2E=1 tests/fm-claude-stop-autoarm-live-e2e.test.sh`:

1. Starts with the reproduced stale-lock state.
2. Receives session start through the tracked SessionStart hook.
3. Completes two tokenless cycles.
4. Checks the competing-live-owner negative control.

`tests/fm-turnend-guard.test.sh` covers the cooperative `--claude` guard, including:

- Monotonic failed-epoch progression.
- The integrated bounded fail-open.
- Post-alarm continuation suppression.
- Positive recovery reset.

[`turnend-guard.md`](turnend-guard.md#regression-coverage) lists that suite's full generation and legacy claim coverage.

## Active limits and verification

The goal is continuity without a Pi, or OpenCode model-memory re-arm step.
No zero-latency guarantee is claimed, because lock verification, watcher startup, and bounded retry delays remain deliberate safety work.
OpenCode support targets persistent TUI sessions rather than headless `opencode run`.

The other harnesses rely on these mechanisms:

- Claude depends on the Stop `asyncRewake` rewake.
- Cursor depends on its awaited stop-hook park.
- Codex uses the [session-bound watcher protocol](supervision-protocols/codex.md).

[`verification/supervision.md`](verification/supervision.md#watcher-continuity) records the current cross-harness live evidence, the dated Stop-owned Claude auto-arm results, and exact opt-in commands.
