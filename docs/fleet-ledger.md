# Fleet activity ledger

The fleet activity ledger is an append-only file that outside tools can read to follow what a firstmate home is doing: which tasks were dispatched, what their workers reported, when a PR became ready for review, when their work merged, and when they were cleaned up.
It is the stable, documented hook for firstmate status; this page is its contract.

## Turning it on and off

Session start enables publication by default; [`configuration.md`](configuration.md#fleet-activity-ledger-configfleet-ledger) owns the flag and startup behavior.
Before a session starts, creating the presence flag manually also enables publication.
While the flag is absent, each producer performs one file-existence test and nothing else: no process starts and nothing is written.

## The file

The ledger is `state/fleet-ledger.jsonl` in that home, in JSON Lines format: one JSON object per line, each ending in a newline.
Records are appended in the order they are written; hourly compaction (see [Limits](#limits)) is the only rewrite.

Every record carries these members:

| Member  | Meaning                                                   |
| ------- | --------------------------------------------------------- |
| `v`     | Record format version, currently `1`                      |
| `ts`    | Unix time in seconds when the record was written          |
| `event` | One of the event names below                              |
| `task`  | The task id, or `primary`, `work` or `home` for home entities |
| `home` | Explicit owning home (older legacy records may omit it) |

Readers must ignore members and events they do not recognize, so later versions can add them without breaking existing readers.

## Events

| Event              | Extra members                                  | Written when |
| ------------------ | ---------------------------------------------- | ------------ |
| `task.dispatched`  | `kind`, `project`, `harness`, `model`          | A new worker or second mate is launched. A relaunch of an existing task is not recorded. |
| `task.status`      | `state`, `key`, `text`, `declared_at`, `status_token` | A complete, nonblank line in the task's status log is captured. |
| `task.pr_ready`    | `pr`                                           | Firstmate records the task's PR as ready for review. |
| `task.merged`      | `via` (`"pr"` or `"local"`), plus `pr` when `via` is `"pr"` | The task's PR merge is recorded, or its local-only branch landed. |
| `task.dispatch_wait` | `home`, `value` | Spawn deferral publishes `{source:"spawn-deferred",project_limit:<number or null>}`; the capacity reminder publishes `{}` when it clears the wait. |
| `task.cleaned_up`  | none                                           | The task's worker and local copy were removed. |
| `call.opened` | `home`, `value` | A structured captain hold is saved or updated. |
| `call.resolved` | `home`, `value` | The captain-hold owner settles the call and announces its resolution. |
| `task.presentation` | `home`, `value` | The presentation owner publishes its saved declaration. |
| `task.changed` | `home`, `value.task` | A canonical backlog row changes; null means removed. |
| `task.completion` | `home`, `value.receipt` | A completion receipt is written or invalidated. |
| `task.usage` | `home`, `value` | The usage owner replaces its cached task totals. |
| `work.aliases` | `home`, `value` | The identity owner saves its resulting reservations. |
| `task.review` | `home`, `value` | The owner changes a result's review mark; value is its presentation read result. |
| `work.structure` | `home`, `value` | The structure owner saves the complete resulting structure. |
| `work.control` | `home`, `value` | The control owner saves its request, scope, state and events. |
| `call.application` | `home`, `value` | The inbox owner records handling of a settled answer; value contains call and answer. |
| `agent.activity` | `home`, `value` | The busy writer accepts an incarnation's state; value contains gen, seq, state, source and event. |
| `agent.retired` | `home`, `value` | The busy writer removes that incarnation; value retains its gen. |
| `agent.liveness` | `home`, `value` | The worker process wrapper observes child start or finishes scope cleanup; value contains state (`alive` or `dead`), source, verdict, spawn gen and observed_at. |
| `primary.final` | `home`, `value` | A verified primary final surface supplies complete text, harness, session and turn. |
| `home.configuration` | `home`, `value` | Explicit configuration publication records lane_capacity, project_capacity and projects text (null when absent). |

For entity events, `home` is the explicit owning home and `value` is the complete resulting entity, without status-text truncation.
Each entity publication contains the entire supplied value, including unchanged members, nested values and nulls; it is not a patch or a reference to another record.
Readers can use an entity value without applying earlier values for that entity; this alone does not reconstruct the complete board.
`call.opened` and `call.resolved` values carry the canonical task row and `call` record, its existing lifecycle `identity` (`hold_set#prior-resolution-count`), `occurrence`, and the canonical `answer` when available, including its separate application state.
Direct status appends and task dispatches carry an optional `observation` containing local inventory, pause/validation, activity and spawn-deferral facts from the canonical fleet snapshot.
That observation can be up to `FM_FLEET_OBSERVATION_REUSE_SECS` seconds old (default 300), plus one refresh. Once it is older, the append still records it while a single refresh runs in the background. Only a home's first observation is taken in the foreground, and a zero window takes every observation in the foreground.
The last status event in a mirrored reply batch carries its task's `wait_until` in UTC, or null when there is no dated pause. The importer records this fact from the mirrored status prefix without sampling the fleet.
Entity events publish their supplied resulting value without sampling the fleet while the producer holds the shared work lock.
Validation samples expire according to their own timestamp and TTL.
Presentation values carry the presentation owner's read result: declaration, outcome occurrence, checkpoint, lifecycle and evidence.
Replays replace the value for that identity; they do not increment counters.
Direct entity writes return failure if publication fails, preserving the already saved canonical change for explicit replay through its owner.
Spawn-deferral telemetry is best-effort, like dispatch telemetry; its canonical marker remains recoverable by work bootstrap and never changes admission.
The primary Stop guard reports capture failure and continues its existing supervision check, so a broken ledger cannot disable supervision.
A crash between the canonical write and append can still omit an event; this is not a transactional journal or a complete board bootstrap.
Backlog mutations use the canonical Markdown parser under the existing work lock, publishing changed rows without a runtime/history snapshot.
Direct edits outside these owners still require explicit publication or canonical recovery.
After editing capacity or the registry, run `bash bin/fm-fleet-ledger.sh configuration` with the owning `FM_HOME`.
The work owner records publication order for backlog changes, presentation updates, completion events, and captain-call events.
These commands return their canonical result once the event is queued.
A detached drainer appends the journal in commit order, in bounded slices, and retries lock contention without delaying the work owner.
A failed append preserves its pending events for the next work publication.
To restart the drain and queue the current task value, run `python3 bin/fm_delivery.py ledger-task --task ID`.
For a saved inbox reply, use `ledger-application --task NOTE_ID`.
These repair commands publish existing facts and never repeat a human answer.

`task.dispatched` members: `kind` is `ship`, `scout`, or `secondmate`; `project` is the project directory name, or `null` for a remote second mate; `harness` names the agent tool; `model` is the requested model, or `null` for the tool's default.

`task.pr_ready` members: `pr` is the PR's full URL.
It is written each time firstmate records a PR for the task, so registering a replacement PR, or the same PR again, writes another record; recording the PR again as part of merging it writes none.

`task.status` members: `state` is the status line's leading word, such as `working`, `needs-decision`, `blocked`, `paused`, `done`, `failed`, or `resolved`, or `null` when the line has none.
`key` is the line's `[key=...]` decision key, or `null`.
`declared_at` is the valid `[at=...]` epoch declared on the line, or `null`; `ts` remains capture time.
`text` is the status line after its first colon, verbatim, capped at 2000 characters; if the line has no colon, it is the whole line.
`status_token` is the existing canonical progress fingerprint through that line's reporting boundary, computed from exact source lines before display truncation.
The presentation lifecycle evidence supplies `status_token` for its checkpoint and `covered_status_tokens` for canonical prefixes only when its status fingerprint still matches.
Projection preserves evidence for a covered prefix, duplicate, or non-reporting status such as `resolved`; an uncovered reporting status requires a new checkpoint, including when an older checkpoint arrives afterward.
Legacy reporting events without a token cannot prove coverage and conservatively require a checkpoint.
The resulting `progress_evidence.status_boundary` records the covered token, received tokens and comparison reason for diagnostics.

Example:

```json
{"v":1,"ts":1790132857,"event":"task.dispatched","task":"fix-login","kind":"ship","project":"webapp","harness":"claude","model":null}
{"v":1,"ts":1790132870,"event":"task.status","task":"fix-login","state":"working","key":null,"text":" bug reproduced"}
{"v":1,"ts":1790133400,"event":"task.status","task":"fix-login","state":"done","key":null,"text":" PR https://github.com/acme/webapp/pull/7 checks green"}
{"v":1,"ts":1790133410,"event":"task.pr_ready","task":"fix-login","pr":"https://github.com/acme/webapp/pull/7"}
{"v":1,"ts":1790133900,"event":"task.merged","task":"fix-login","via":"pr","pr":"https://github.com/acme/webapp/pull/7"}
{"v":1,"ts":1790133960,"event":"task.cleaned_up","task":"fix-login"}
```

## Limits

- A worker using the current status command in its instructions records its line immediately after appending it, while the ledger is enabled.
  The supervision monitor's regular poll is the backstop: it records any line the immediate write missed, and does not record again a line that write already recorded.
  Uninstrumented writes still trail the status log by up to one poll interval, or until the monitor next runs when none is running:
  - lines from workers whose instructions predate this, or that append without running the instruction's full command;
  - lines written while the immediate record fails, for example when the ledger file cannot be written.
  Recording `task.pr_ready`, `task.merged`, or `task.cleaned_up` first records that task's pending status lines.
- Captured status lines are delivered at least once unless a write fails or a crash loses unflushed records: an interrupted capture can repeat records, so a reader that must not double-count should tolerate duplicates.
- A status record can appear just before its task's `task.dispatched` record when the worker writes a status line in the moment between its launch and that record.
- When a home turns the ledger on, status lines already in a live task's log are recorded on that task's next capture (which may be a worker status command, PR registration, merge, cleanup, or monitor poll); tasks dispatched or cleaned up while the flag was absent have no record of that.
- There is no sequence number and no gap detection.
- Writes are plain appends with no forced flush to disk, so a machine crash can lose the newest records.
- The first write after an hour since the last compaction (or with no `state/.fleet-ledger.compacted` mark) compacts the file under the writer's lock and replaces it by rename.
  It keeps the latest record for each home, task and event, and for a task cleaned up it keeps only its latest `task.dispatched` and what was recorded from its latest `task.cleaned_up` on; it drops unreadable lines.
  It removes the historical fleet `observation` from a retained dispatch when the latest cleanup for that task and home is a complete version 1 record written after the dispatch.
  For this match, a legacy record with no `home` belongs to the ledger's owner.
  Bootstrap reads only those records, so a fresh base is the same before and after; history older than that is not kept.
  A reader that sees a new file identity, or a file shorter than its offset, continues from a fresh canonical base (`work bootstrap`), never from an earlier cursor or projection.
- The ledger copies status text verbatim from the home's `state/` directory and adds no scrubbing, so give its readers exactly the trust you give `state/`.
  Entity events also contain complete private call, answer, presentation and final-message text.

## Not included

These are possible follow-ups, deliberately left out of this version:

- session start, away-mode, and quiet-mode events;
- sequence numbers and gap detection;
- rotation and continuity across rotated files;
- backfill or replay of events from before the ledger was turned on;
- secret scrubbing beyond what status lines already contain, and privacy guarantees stronger than those of `state/`.

`bin/fm-fleet-ledger.sh`'s header owns the writer mechanics and lists every producer.

## Harness coverage

Claude's asynchronous final writer captures the primary final and updates the supervision host's dialog mirror from the same Stop payload, only in the primary checkout with verified session-lock ownership.
Codex's asynchronous Stop hook captures the primary final when project hooks are enabled and trusted.
If project hooks are unavailable, a Codex primary can launch with `-c 'notify=["bash","/absolute/firstmate/bin/fm-primary-final.sh","codex"]'` to capture normal finals through its verified notify surface.
Combine it with an existing notify consumer if one is configured.
Codex workers publish normal completion through their existing notify command, bound to the busy generation; this does not enable hook trust or change the rollout classifier.
Other adapters' turn activity comes from their existing busy writer.
A final capture never identifies a free-form question semantically, opens a call, resolves an answer, closes a task or releases a lane.
Structured question interception and error/interrupt coverage beyond the existing verified adapters are unavailable, not inferred from documentation.
A chat answer still goes through `fm-captain-hold.sh answer` with the current expected identity; arrival of chat text does not settle a call.
The common worker wrapper stages both liveness transitions locally, and the watcher's ledger capture publishes them under the ledger lock.
Capture retries staged transitions after a restart and uses their event ids to acknowledge a replay without appending it twice.
A delayed transition from an older generation remains in the stream until compaction without changing the current worker state.
It includes relaunches, changes occupied-agent counts without completing the task, and survives a killed harness while the wrapper remains alive.
Killing the wrapper itself with SIGKILL or losing the host can still omit the exit event; secondmate launches do not use this wrapper.
macOS Codex activity remains unknown outside its normal-completion notify signal.
Run `FM_FLEET_LEDGER_LIVE_E2E=1 bash tests/fm-fleet-ledger-live-e2e.test.sh` to refresh real primary-final evidence on either platform.
