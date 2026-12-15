# Agent lifecycle control plane

Firstmate talks to a running agent two ways, and they are not the same channel.

The **data plane** is [`bin/fm-send.sh`](../bin/fm-send.sh): conversational text for the agent to read.
For a `kind=secondmate` target it always prepends the from-firstmate routing marker, because a secondmate is itself a firstmate and its reply must come back through the status path rather than a chat nobody reads.

The **control plane** is [`bin/fm-control.sh`](../bin/fm-control.sh): allowlisted lifecycle verbs addressed to an exact task id.

The split exists because the data plane's marking is exactly right for a message and exactly wrong for a lifecycle command.
A routing-marked `/quit` arrives as ordinary chat - `[fm-from-firstmate] /quit` - which the agent reasons about instead of executing.
The failure repeated across harnesses and homes, and the workaround (remember to use an unmarked send for agent-control commands, and improvise the right key or command per harness) lived only in agent prose, so it failed again every time a session did not happen to recall it.

## Authorized task material

Use [the scoped delivery form of `fm-send.sh`](../bin/fm-send.sh) to deliver Firstmate briefs, diffs, verdicts, reports and reproductions under a standing grant.
It accepts an exact home-local ship or scout task ID whose recorded project shares Firstmate's Git lineage and whose launch metadata identifies a native Codex or Claude worker.
The final check reads the home's current grant while the target metadata is locked, then records the literal text in the existing private inbox.
The terminal receives the ordinary inbox notice.
The recipient's acknowledgement establishes handling.
Redirect a report or diff on standard input to keep the body out of the command line.

Use the [existing standing-grant record](../UPGRADING.md#standing-grants) with action `send-internal-task-material-to-codex` or `send-internal-task-material-to-claude` and scope `firstmate`.
An existing scoped `send-internal-review-verdict-to-codex` entry still covers Codex verdicts and their reproduction material.
When that entry's documented decision also covers other material or a second harness, transcribe the authorized scope into the corresponding action entries using the original decision as the source.
Removing all matching entries revokes the permission for future sends through this form.
Material outside the recorded scope remains pending when the check refuses it.

Firstmate controls project and destination validation, standing-grant lookup and delivery to the private task inbox.
The sender and recipient runtimes separately control command execution, inbox access and external approval decisions.
Codex exposes approval policy and reviewer configuration, and Claude Code exposes tool and directory permissions subject to managed settings.
Neither documents an interface that imports a Firstmate standing grant as approval of a particular reviewed tool action.
When a provider denies a send before the command runs, retain the denial and the undelivered material as the outstanding result.
[Codex approvals](https://learn.chatgpt.com/docs/agent-approvals-security) · [Claude Code permissions](https://code.claude.com/docs/en/permissions)

## What the control plane owns

`bin/fm-control-lib.sh` is the single executable owner of three capability tables, which have no side effects, so they can be read as a contract:

- The **verb allowlist**: `interrupt`, `exit`, `relaunch`, `park`, `resume`.
  There is no arbitrary-text and no generic raw-key entry point.
  A caller either names an allowlisted verb or is refused.
- **Per-harness mechanics**: the key that cancels a running turn, how many times it must be delivered, whether the composer needs clearing afterwards, the command that exits the agent, and which task kinds the adapter is verified to run.
  These were previously carried only in the [`harness-adapters`](../.agents/skills/harness-adapters/SKILL.md) skill's tool references, which now point here.
  `bin/fm-send.sh`'s `--key` path reads the composer-clear table from this owner too, rather than keeping a second copy of it.
- **Per-backend capability**: which named keys a runtime backend can deliver, and whether it has a recovery-grade agent-state classifier able to prove an agent stopped.

The [endpoint-absence proof](#reclaiming-a-task-whose-endpoint-is-gone) below is the only function here that runs backend reads; sourcing the file is still free.

A recorded `harness=` is not always an exact adapter name: a task launched from a raw command records that command's basename instead.
`fm_control_harness_family` is the one place that prefix rule is stated, and an unrecognized value resolves to no adapter rather than being guessed into one.

## Verbs

| Verb | Effect | Postcondition |
| --- | --- | --- |
| `interrupt` | Deliver the harness's verified interrupt sequence while leaving the agent running. | Delivery succeeds while the endpoint still exists and the agent is still alive where the backend can classify that; cancellation is confirmed only from an adapter-owned acknowledgement and otherwise reports `cancel=unconfirmed`. |
| `exit` | Stop the agent, preserving the endpoint, the worktree, and every uncommitted change. | The backend's recovery-grade classifier reports the agent gone. Already-stopped is idempotent success. An endpoint reading `missing` goes through the same [absence proof](#reclaiming-a-task-whose-endpoint-is-gone) the reclaim uses before anything is claimed about it, and ordinary missing records have a proof only on Herdr: proven gone reports `endpoint-gone` (the agent went with it, and the endpoint this verb normally preserves did not survive), a pane that turns out to be there and idle is the ordinary `already-stopped`, one whose agent is back takes the ordinary interrupt-then-exit path. An ordinary tmux `missing` refuses; the deliberately parked case follows the saved-socket boundary described below. |
| `park` | Save a waiting worker and close its agent and endpoint. | The endpoint is absent and its work and saved continuation remain. |
| `resume` | Reopen a parked worker, restoring it into a new pool allocation when its worktree was archived. | The replacement is alive; a missing native session has an explicit fallback reason, and pool exhaustion leaves a capacity wait. |
| `relaunch` | Replace the running agent with a new one in the same worktree - and the same endpoint whenever that endpoint still exists - on the exact recorded adapter or an explicitly chosen harness, model, and effort. | The new agent is alive on the endpoint the task's record now names, and that record names the harness that is actually running. |

An exit that delivers lifecycle input but cannot prove the agent stopped fails with `exit=unconfirmed`, reports the observed agent state and any interrupt cancellation claim, and never claims that nothing changed.
Interrupt never rewrites busy state as proof of its own success.
Claude exposes no lifecycle acknowledgement for a manual interrupt, so delivery succeeds with `cancel=unconfirmed` and its adapter-owned busy state remains as observed.
An interrupt whose first press shows no running turn stops there and reports `cancel=not-running`, leaving busy state untouched; a picker a mistimed press opened is closed with one Escape and reported as `revert-picker=dismissed`, and `exit` refuses to type into an open picker.
[`bin/fm-control-lib.sh`](../bin/fm-control-lib.sh) owns the arm signal, press gap, and picker signal.

An interrupt is not complete until the composer is empty.
The clear is refused before anything is sent when the recorded backend cannot deliver it.

`exit` reads the composer's state before typing the exit command and requires the exact `empty` verdict; a `pending` verdict refuses by naming the pending text, and any other verdict (`unknown`, `pending-unproven`, or an unreadable read) refuses as not proven empty, matching the fail-safe contract every other consumer that can overwrite composer input follows.
`exit` never confirms a recognised dialog that a further Enter would answer, whether the dialog was open before the exit command was typed or the submitting Enter opened it.
Claude's background-work exit picker is cancelled with its own Esc, which keeps the agent and its background tasks running, and `exit` reports `exit-deferred` with status 75.
A deferred relaunch restores the original instructions.
The automatic worker relay retries after the agent's next completed turn or from verified idle after a cooldown when no turn-end notification arrives.
Any other recognised dialog is refused as `blocked on a prompt` with no key sent.
A stopped agent whose pane still shows the dialog text is not refused.
Every failed stop, including one inside `relaunch` or `park`, also prints the endpoint's last visible rows, so a dialog no adapter recognises (an update notice, a trust prompt) is named by its own screen.
[`fm_composer_blocking_dialog`](../bin/fm-composer-lib.sh) owns the recognised set, which today is only Claude's background-task exit picker; [its verification record](verification/runtime-backends.md#claude-background-task-exit-picker) lists the dialogs that are not covered.

**Teardown and discard are not verbs and will not become verbs.**
`exit` stops an agent and preserves everything else.
Removing a worktree or discarding work stays with [`bin/fm-teardown.sh`](../bin/fm-teardown.sh), which owns the landed-work test.
Parking closes only the task endpoint and preserves its work and records.
Use `bin/fm-crew-state.sh <id> --json` to compare `declared_state`, the worker's resolved status declaration, with `state`, the reconciled result, and `agent_state`, the observed turn or pane.
A worker can declare `done` and still be blocked by a delivery check.
A shell without an agent and a missing pane are distinct from an idle agent.
Use `background_jobs` for tests that continue after a turn.

**Park and resume preserve a waiting task.**
The [control command header](../bin/fm-control.sh) owns the saved record and resume mechanics.
Codex and Claude resume the parked launch's exact recorded chat when readable; an unavailable identity produces an explicit fresh-chat fallback with the saved progress note.
A response remains in the existing steering inbox if startup fails.
Maintenance can archive the worktree of a parked or finished task after more than a day without use.
The task keeps its branch, Git checkpoint, progress and inbox, and `resume` restores its commit, index and local edits before starting the replacement.
Firstmate retains a copy when it cannot verify custody, when it finds ignored or nested local data, or while delivery still needs the copy.
When the pool is full, dispatch first attempts to return the oldest eligible copy.
Automatic branch-preserving closes during maintenance and pool recovery share the [worker completion guard](../bin/fm-watch-close.py) and its five-minute default deadline.
If another close owns the guard or the archiver loses its owner, Firstmate defers the request and checks the task again before returning the copy.
If no copy can be safely returned, the task waits for capacity with the recorded reason and original request.
The watcher can park an idle worker waiting on a declared dependency, blocker, decision or deadline, including one allowed to work during a general pause.
Its wait and inbox remain available for a response while its endpoint is closed.
A tmux resume requires the same live socket saved before parking; an ordinary missing tmux record still refuses recovery across an unknown socket.
Relaunch remains the fresh-chat operation for ordinary recovery.

**Delivered workers close on their own unless a live board needs them, and a batch view shows which.**
The watcher keeps a delivered worker open, once explained, while it owns an open review board (`bin/fm-lavish-watch.sh owned`) or when that list cannot be read.
`bin/fm-close-delivered.sh list` shows each worker's result, pane, board owner and a `safe` or `keep: <reason>` verdict together; `close <task-id>... | --all-safe` closes the safe ones with one progress line each, through teardown and then park, so unlanded work is kept and nothing is discarded.

Automatic resume reuses the parked launch's recorded harness, model, and effort.
An operator can choose the next profile while a worker is still busy or waiting.
Run `bin/fm-control.sh <id> resume --record-for <spawn_gen> --harness <name> --model <model> --effort <level>` using the current launch generation.
This writes a task-local choice without starting or stopping a session, taking a slot or lifting a hold.
Ordinary resume applies the complete choice only to that generation.
Explicit resume flags take precedence. A failed attempt keeps the choice and a successful resume clears it.
For an older record with an incomplete profile, resume can use an unambiguous dispatch profile.
Firstmate supplies explicit profile flags if that policy requires a choice or the saved profile is invalid.
When the chosen harness differs from the parked launch's harness, resume starts a fresh chat with the saved progress note and retains the pending message.
A direct `relaunch` remains a deliberate fresh-chat recovery operation.

## Transactional relaunch

`relaunch` and parked-worker resume share a transaction journal at `state/<id>.control-relaunch` and preserve the prior record beside it.

1. **Resolve the profile.**
   An explicit `--harness`, `--model`, or `--effort` wins.
   Without an explicit harness, a `kind=secondmate` task re-resolves its [configured runtime pin for that mate](configuration.md#choose-the-secondmate-harness) before the checkpoint.
   A ship or scout keeps the harness already recorded for it, because that harness comes from firstmate's dispatch-profile judgment at intake and must not be silently re-read from configuration.
   A recorded raw-command basename that differs from its resolved adapter cannot reproduce the command actually running, so relaunch refuses before the checkpoint unless the caller passes an explicit `--harness` to choose the replacement runtime deliberately.
   A harness change resets model and effort unless they are named too, because a model chosen for one adapter does not transfer to another.
   A Claude or Pi replacement must also pass the home's [worker account pin](configuration.md#worker-account-pin-configclaude-account), or a secondmate's own [per-secondmate account pin](configuration.md#per-secondmate-account-pins) when one is set, so a pin that no longer resolves or is signed out refuses before the old agent stops.
   Ship and scout replacements also pass the [worker tool exclusion checks](configuration.md#worker-tool-exclusions-configcrew-exclude-tools) at this step.
2. **Safe checkpoint.**
   The recorded worktree must exist and be a worktree root; its head and dirty state are recorded.
   Before a live Herdr handoff, control also verifies the [replacement route](herdr-backend.md#presentation-journal).
   For a `kind=secondmate` task, the home's identity marker must match and its child records must be readable, so a relaunch can never strand child work behind an unreadable home.
   A secondmate's own crewmates run in their own endpoints and outlive its relaunch; the relaunched secondmate reconciles them from its home's durable records at startup.
3. **Record the note.**
   A ship, scout, or host relaunch requires `--note`, because the replacement inherits the local copy but none of the conversation; the note is included in its launch instructions.
   A secondmate relaunch does not require one and never rewrites its standing charter.
4. **Stop the old agent** through the `exit` verb, with its postcondition.
5. **Launch the replacement** through its single owner, `bin/fm-spawn.sh --relaunch`, which reuses the recorded worktree instead of creating one, adopts a surviving endpoint when its presentation still matches, clears the previous harness's per-task wiring, and arms a fresh busy generation.
   When the recorded endpoint is proven gone rather than merely idle or unreachable - which only Herdr can establish - the launch owner creates one fresh endpoint in that same worktree and the republished record rebinds the task to it - see [Reclaiming a task whose endpoint is gone](#reclaiming-a-task-whose-endpoint-is-gone).
6. **Preserve runtime-bound status authority where supported.**
   The endpoint's runtime may bind pane status to one session identity; the launch owner preserves it only when that runtime records a reference the replacement adapter can consume, and otherwise launches the ordinary fresh session.
   This reference is a launch input, never authority to send, close, or act on the pane.
   [`docs/herdr-backend.md`](herdr-backend.md#agent-status-authority-and-relaunch) owns the mechanism and measured behavior.

Switching harness is therefore one ordinary relaunch rather than a separate mechanism.

### Automatic worker context handoff

Worker Claude Stop and Codex completed-turn callbacks have a bundled relay-lite checker, delivered with the checkout.
The worker finishes its current operation and prepares a handoff note through its existing steering inbox.
The owning watcher then performs this same relaunch outside the worker's process scope and emits a session-history check wake for the primary.
An unavailable Herdr route reports each unchanged reason once while automatic retries remain pending.
If the route changes during exit, the failure points to the transaction journal with the original worktree checkpoint, saved note and recovery instructions.
Dead-worker recovery includes the original handoff with its new instructions only when the failed transaction still matches the same launch, endpoint, worktree and saved note.
Secondmates keep their primary relay integration.
The checkout's `defaults/config/relay-lite.json` supplies thresholds when an installation has no `config/relay-lite.json`.
An installation configuration replaces the default as a whole, including empty threshold maps and zero thresholds that disable relay.
Missing checker or measurement leaves the worker running and emits a diagnostic.
Checker discovery, safe-point files and callback mechanics belong to [fm-worker-relay.py](../bin/fm-worker-relay.py); active harness evidence belongs to [runtime verification](verification/runtime-backends.md).

### Reclaiming a task whose endpoint is gone

A Herdr pane or workspace can be destroyed out from under a live task by churn or a session restart.
The task's worktree, branch, commits, and uncommitted changes all survive that; only its terminal does not.

**Ordinary reclaim is Herdr-only.** On tmux without a deliberate parking record, both verbs refuse a `missing` endpoint, leaving it exactly as deadlocked as it was before this mechanism existed - deliberately, and with the reason stated rather than guessed past.

Two endpoint verdicts are agent-free, and both license a relaunch:

- `dead` - the endpoint exists and confidently holds no agent. It is **adopted**, so the task keeps its exact recorded address.
- gone, **proven** - there is no endpoint and therefore no agent, and it cannot be adopted, so the launch owner **creates one fresh endpoint in the recorded worktree** and the republished record rebinds the task to it.

That proof is its own step, because the classifier's `missing` is not one state: it conflates *the endpoint was destroyed* with *the endpoint is unreachable from here right now*.
An unreachable endpoint can still hold the live agent a rebind would duplicate, so absence is proven and never inferred from a failed read - and whether it is provable at all is a property of the backend:

- **Herdr can prove it.** Every read goes through the adapter's `--session <session>` CLI, so the recheck starts and reads the session the *record* names, through that session's own socket.
  It starts that server (only the server: no workspace and no tab are created) and **re-reads the recorded pane**.
  `dead` means the pane survived the restart and is adopted after all, with no second tab; `alive` means the agent came back and refuses; only a second `missing` proves the pane itself did not survive ([`docs/herdr-backend.md`](herdr-backend.md) "Restart and liveness behavior").
  That server start is a real side effect, and the parenthetical above does not cover it: when the recorded session's server no longer exists at all, the probe stands a fresh empty one up in order to ask, and nothing afterwards uses it.
  So in that state `exit` - which otherwise reads as a read-only inspection - leaves an idle herdr server behind.
- **tmux cannot.** `list-windows -a` describes only the tmux server the *current process* addresses (its `TMUX_TMPDIR`/socket), and a task record carries no socket identity for its endpoint.
  A different but running server would answer "not anywhere" about a window it was never able to see, so a server-wide read cannot tell a destroyed window from one on a server this process cannot address.
  There is no read available that closes that gap, so an ordinary tmux record refuses - for a renamed session, a moved window, a foreign socket, and a dead server alike.

Every transient or self-contradicting read stays `unreadable` or `ambiguous` and still refuses, so a momentary backend failure can never be mistaken for absence.

That proof has one owner for the whole control plane (`fm_control_endpoint_absence_verdict` in `bin/fm-control-lib.sh`), so `exit` and `relaunch` cannot reach two different answers about one endpoint.
`exit` reports what the proof established and nothing more - see its row in the verb table above.

What a reclaim is not:

- It is **not a teardown**. The worktree is reused exactly as the previous agent left it; nothing unlanded is ever discarded, and the ordinary `--note` requirement still applies.
- It does **not** change the task's identity. The task id, its armed poll and registration, and its status log are untouched; only the endpoint binding in the record moves.
  A ship, scout, or host reclaim puts the required `--note` in the replacement launch instructions and preserves its history in `data/<id>/progress-notes.md` without rewriting the authority-bound brief.
  Notes retained in older briefs stay recoverable there; the launch includes only the current handoff.
  A secondmate's standing charter is never rewritten.
- It is **not** a peer seat's operation. `fm-control` resolves an exact task id against **this** home's `state/`, so only the home that owns the task can reclaim it.
- It does **not** cover a secondmate. A secondmate whose endpoint is gone already has one recovery path - `bin/fm-spawn.sh <id> --secondmate`, driven by the session-start sweep or the watcher's liveness tick - so control-plane reclaim refuses and names it rather than becoming a second path to the same outcome.

The re-created tab is opened in the herdr session the record names, never in whichever session the recovering seat happens to sit in - relocating a task onto another herdr server would be an identity change published as a self-consistent but wrong record.
Herdr replacement placement follows the [presentation recovery contract](herdr-backend.md#operational-compromises), including restoration of a missing or previously flattened task’s dedicated space.
When presentation is disabled or unsupported, the ordinary flat container follows the reclaiming seat within the recorded session.
A cross-session launcher identity refuses that flat placement; a plain shell without a launcher identity resolves the recorded session's labeled home container.
The pane id necessarily changes when its original endpoint is gone, and metadata follows the replacement.

**A refusal before the record is republished closes the new pane.**
The new pane holds only a bare shell until the harness is delivered after publication, so the spawn's abort cleanup closes that exact pane while the record still names the old, gone one; a fresh spawn that fails before its record survives closes its new endpoint the same way.
The worktree and the task's records are unaffected either way.

### Failure and rollback

- A refusal **before** the agent is stopped leaves the durable record and the instructions byte-identical.
- A launch failure **after** the agent is stopped restores the prior durable record, keeps the progress note so a later recovery still has it, marks the journal `failed:launching`, and reports plainly that no agent is running and where the work is preserved.
- If the launch owner already published the new record but no running agent can be confirmed, the new record is kept: the task is recorded on the new harness with no agent confirmed, which is exactly what recovery reconciles.
  Rewriting it back to the old harness would be a second, worse inaccuracy.

## Fail-closed boundaries

- Targeting is exact.
  Only a bare task id with a `state/<id>.meta` record in this home is accepted, and that record must pass the shared endpoint-identity validation.
  A legacy `fm-<id>` window label, an explicit `session:window` endpoint, and a record whose `endpoint_task_id` names another task are all refused.
- A remotely placed secondmate is refused by name.
  Its agent runs on another host, so none of the postconditions this plane verifies could be read for it here; local endpoint validation would refuse the record regardless, because `window=remote:<id>` can never match a local backend's required shape.
  Drive that lifecycle on its own host and reconcile it through the secondmate recovery path.
  For `relaunch`, drive the host through [`bin/fm-remote-secondmate-relaunch.sh`](../bin/fm-remote-secondmate-relaunch.sh), which runs `bin/fm-on.sh <id> fm-remote-secondmate-control.sh relaunch ...` and then republishes this home's route record from the identity the host confirmed; the host-local leg runs this same plane against a record that is ordinary and local there, so every checkpoint, journal, rollback, and postcondition below applies unchanged ([`docs/remote-secondmates.md`](remote-secondmates.md)); `interrupt` and `exit` have no such route.
- An unverified harness is refused rather than guessed at.
- An implicit relaunch from a prefixed raw-command basename is refused before the agent or durable state is touched because its original launch command cannot be reconstructed.
- An adapter that is not verified for this task's kind is refused **before** the running agent is stopped, not after.
- A backend that cannot deliver the harness's interrupt key, or the composer clear that key needs, is refused rather than sent a different key.
- `exit` and `relaunch` require a backend with a recovery-grade agent-state classifier - tmux and herdr - because without one the "the agent stopped" postcondition cannot be proven.
- An ambiguous or unreadable endpoint state refuses.
  Only a positively classified state acts.
- `exit`'s composer-empty check, above, is itself a fail-closed boundary that `relaunch` inherits by stopping the old agent through `exit`.
- `fm-spawn --relaunch` independently refuses unless the endpoint is positively agent-free - either a `dead` endpoint that survives, or a Herdr endpoint proven gone by the absence proof above - so a replacement can never join a live agent.
  An `alive`, `ambiguous`, or `unreadable` verdict all refuse, and so does any endpoint whose absence is not provable, which on tmux is every `missing`; absence is claimed only from positive evidence of it.
  It also requires the shell to be in the recorded worktree: every backend gets one explicit `cd` to the recorded path, then a pre-launch path read that refuses before any harness starts unless it confirms the endpoint is sitting in the recorded copy.

## Capability matrix

Backend capability comes from each adapter's real surface, not from a policy choice.

| Backend | Escape | Enter | Ctrl+C | Ctrl+U | Recovery-grade agent state |
| --- | --- | --- | --- | --- | --- |
| tmux | yes | yes | yes | yes | yes |
| herdr | yes | yes | yes | yes | yes |

Per-harness interrupt keys, repeat counts, composer clears, exit commands, and supported task kinds live in `bin/fm-control-lib.sh` and are exercised for every verified harness by `tests/fm-control.test.sh`, with adapters outside its lane pinning their control mechanics in their own harness suites.
The empirical basis for each adapter's value is the `harness-adapters` skill's verification record for that adapter.

## Verification

- `tests/fm-control.test.sh` - the adapter contract for its verified-harness lane (adapters outside the lane pin their control mechanics in their own harness suites), the backend capability matrix, exact-id scoping, the closed verb list, the busy, idle, dead, and idempotent lifecycle cases, and marker non-regression, all against a stubbed session provider.
- `tests/fm-control-relaunch.test.sh` - the relaunch transaction: identity preservation, harness switching, the progress note, checkpoint refusals, rollback after a failed launch, and the endpoint-absence proof both verbs share - the Herdr reclaim of a destroyed endpoint, and tmux refusing one it cannot prove absent.
- `tests/fm-control-herdr-smoke.test.sh` - the second state-verified backend against the real herdr binary, on an isolated throwaway lab session.
