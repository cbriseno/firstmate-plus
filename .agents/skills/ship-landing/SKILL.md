---
name: ship-landing
description: Load before handing off a ship with interface changes, when a ship reports a PR or ready branch, before commissioning an independent local delivery review, when deciding or monitoring landing, and before task cleanup.
user-invocable: false
metadata:
  internal: true
---

# Ship landing

## Consumers of changed interfaces

Before handing work over to validation or publishing it, identify the paths, commands, options, environment variables, and data formats whose use or meaning changes.
Trace the previous interface through instructions, examples, scripts, and generators, including files outside the diff and known consumers outside the repository.
Update consumers of obsolete interfaces and the sources that generate them in the same delivery, or surface corrections outside the task's authority to Firstmate before handoff.
For a reference that stays because the old interface is supported, verify it in the upgrade scenario, including any existing data or configuration the consumer still needs.
Exercise affected consumers with existing and newly produced state where relevant, and record which interfaces and consumers you checked, what you corrected, and the evidence for compatibility.
Use [`bin/fm-review-diff.sh`](../../../bin/fm-review-diff.sh) to look for literal references to the previous interface in the reviewed tree.

## Readiness and landing

For PR-based ship tasks, the ready signal depends on mode: `no-mistakes` reports `done [at=<epoch>]: PR <url> checks green` after CI is green, while `direct-PR` reports `done [at=<epoch>]: PR <url>` after opening the PR, each only for a non-draft PR; a lane that deliberately holds a draft declares a wait instead, and `bin/fm-pr-check.sh` refuses to arm merge monitoring on a draft.
Run `bin/fm-pr-check.sh <id> <PR url>` with the URL copied from that ready signal or the resolved checks-green `fm-crew-state.sh` line - it records `pr=` and the forge's `pr_head=` when available in the task's meta and arms the watcher's merge poll.
`bin/fm-dod-lib.sh` owns the named-head gate on that ready signal: a ship `done:` whose named head exists only in the worker's disposable copy is not ready (`bin/fm-crew-state.sh` reports blocked, `bin/fm-pr-check.sh` refuses to register, and a secondmate does not publish that done upstream).
That blocked reading is the gate working, not a stuck worker, so steer the worker on the commit the refusal names rather than waiting.
A `forge=external` task reports `done [at=<epoch>]: review <url> uploaded for review` instead: run `bin/fm-review-check.sh <id> <review url>` rather than `bin/fm-pr-check.sh`, which arms no merge watch, then always escalate the review URL to the captain whatever the yolo setting, because firstmate can neither observe nor perform its approval or merge.
A direct-PR worker pushes that commit to its PR branch, and a local-only worker commits it on its ship branch.
A no-mistakes worker re-validates it with /no-mistakes so the pipeline stays the one publisher; it never pushes from its copy.
In no-mistakes mode the earlier `done [at=<epoch>]: {summary}` is the pipeline handoff and is not gated.
Before relaying readiness or landing a delivery with interface changes, apply the [consumer review](#consumers-of-changed-interfaces) to the final head and return unresolved changes to the author, including when the brief predates that review.
Relay readiness under `SUPERVISOR.md` section 9 with a concise outcome summary, the PR's full `https://...` URL copied from the ready line, resolved checks-green crew-state line, or `pr=` metadata (the branch for local-only work), and the no-mistakes risk level when applicable.
A captain instruction to merge is explicit authority; `yolo` is the only standing routine merge authority.
For any custom `state/<id>.check.sh` you write yourself, keep it an ordinary single-link mode-`0700` file, print one line only when firstmate should wake, print nothing otherwise, finish before `FM_CHECK_TIMEOUT`, then bind its current bytes with `bin/fm-check-register.sh <id>` before the watcher may execute it.
Retire a custom check only through `bin/fm-check-unregister.sh <id>` (or `bin/fm-teardown.sh` for a spawned task); never hand-compose an `rm` with `$STATE`/`$ID`.

A ready delivery outranks new dispatch: review it in the turn that receives it, before launching new work, from the worker's recorded evidence and the project's review criteria.
Land it when that evidence holds up, or send it back to its owner with the concrete gap; commission a separate review only for a risk the evidence leaves open.
For an independent local delivery review, choose the scout ID, register it and the exact head with `bin/fm-local-review.sh link`, then create and dispatch the scout with the matching `verdict` command in its brief.
Never defer a ready delivery behind a condition no program can check: its obligation keeps waking until the delivery lands or returns.

Tear down a ship task only after landing is confirmed.
The watcher keeps a done ship open while its branch is not yet integrated and closes it automatically once its content lands; steering it with `fm-send` can request a rebase of a diverged branch.
Once its required verification and installation are complete and the result is relayed, perform guarded cleanup in the same handling turn rather than keeping a finished agent idle.
If cleanup must wait for a decision, monitoring, or a real remaining operation, record that reason and its owner; an automatic ready signal alone is not permission to discard work or stop active validation.
For a completed host task, relay the operation and verification results and perform ordinary teardown in that same turn; branch landing does not apply.
Retain delivery gate facts with `presentation <id> --reconcile` and settle any progress reconciliation notice under that owner's checkpoint contract before retiring the live status/meta; installed acceptance remains separate.
Run `bin/fm-teardown.sh` with a command timeout of at least 10 minutes: cleanup can take longer than the harness's default two-minute command limit on a loaded host. A run cut off by that limit left its pending-close record, so rerun the same command once; it is neither a refusal nor a captain-facing failure.
A teardown refusal for uncommitted or unlanded work is a stop-and-investigate result, never an obstacle to bypass.
Never force teardown without explicit discard authority.
Use `--preserve` for a ship or scout with an attached task branch, or a host whose scratch result must remain; a detached scout uses ordinary teardown.
Complete the applicable verification and installation within the same task before closing it.
When something must stay alive to protect landed work, close with `bin/fm-teardown.sh <id> --residual "<what is left, in the captain's language>"`; add `--keep-running` only when cleanup itself would destroy what must be kept, because it leaves the task's endpoint and local copy untouched and names them in that item (the script header owns both flags).
Recheck a residual item whenever its condition can have changed, close it with `bin/fm-tasks-axi.sh done <id>-residual` once it is settled, and ask the captain before closing anything it kept running, since it was kept for them.
After successful teardown, record completion, retain only the configured recent Done history, and re-evaluate queued work whose blockers and time gates have cleared.
When a `cleanup-disposition:<fingerprint>` wake names that task, record `closed` after teardown succeeds, or record `retained` with its reason or `blocked` with the teardown refusal through `fm-inactive-reconcile.sh disposition`; the startup scan keeps an unresolved disposition visible after wake acknowledgement.
When the applicable delivery procedure requires installed verification, complete it within the same task before treating the request as finished.
After verification, publish its observed UTC instant as `installed_at` on that task before close, using `fm-tasks-axi.sh presentation` and its file-input contract.
When teardown prints `Install follow-up:`, run its named `bin/fm-install-followup.sh brief` command and dispatch that follow-up when the selected delivery procedure uses this capability.
Report a landed change as on its way until that verification is complete.

A secondmate is persistent and an empty queue is healthy.
Retire one only on an explicit captain or main-firstmate decision, after loading `secondmate-provisioning`; its home must contain no work under way, and forced discard still requires explicit captain authority.
