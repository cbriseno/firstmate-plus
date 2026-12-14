# Codex

Verified on 2026-06-11 with codex-cli 0.139.0 unless a fact gives a newer version.

## Operating facts

| Fact | Value |
|---|---|
| Busy state | Verified native Linux workers use their process-owned rollout through `../../../bin/fm-codex-activity.py`; unsupported launches and uncertain evidence stay unknown. Current capability evidence is in [runtime verification](../../../../../docs/verification/runtime-backends.md#codex-worker-activity). |
| Exit command | `/quit`; its slash popup needs about one second between text and Enter, which the shared submit path used by the control plane handles. |
| Interrupt | Single Escape. |
| Skill invocation | `$<skill>`, for example `$no-mistakes`; `/<skill>` is Claude-only and Codex rejects it as "Unrecognized command". |
| Resume | `codex resume <session-id>`, using the id printed on quit. |
| Model flag | `--model <model>`. |
| Effort flag | `-c 'model_reasoning_effort="<low\|medium\|high\|xhigh\|max>"'`, verified on codex-cli 0.142.1 whose installed schema contains `model_reasoning_effort`, active config uses it, and bundled catalog advertised only the first four values while omitting `max`; current codex-cli 0.153.4 catalog data at `${CODEX_HOME:-~/.codex}/models_cache.json` advertises `max` for `gpt-5.6-luna`, which Firstmate passes for that model. |
| Model discovery | Open the current interactive session's `/model` picker. |
| Approval posture | See [`Codex automatic approval review`](../../../../../docs/configuration.md#codex-automatic-approval-review) and [`persistent failover`](../../../../../docs/configuration.md#persistent-managed-policy-failover). |
| Marker | None; identity comes from ancestry, and `../../../bin/fm-harness.sh` is what keeps a retained foreign `CLAUDECODE` from renaming it. Verified on 2026-09-01 with codex-cli 0.152.0: the pane process is the `node` npm shim and the native `codex` binary runs as its foreground child, so a tool subprocess reaches the native name directly while the shim itself is identified from its script path. |

A directory trust dialog appears on the first run for a folder ("Folder access ... Trust this folder?", rows "1. Trust and continue" and "2. Back to Agent Command Center", recorded on Codex 0.169.0).
The captain's standing approval covers it for the directory a spawn launched in, and `../../../bin/fm-startup-dialogs.sh` accepts it with Enter right after launch only when the path shown is that directory; any other folder is left for the operator.
The decision persists for the repository, so later worktrees of the same project skip it.

## Parked chat resume

The control plane resolves the parked launch’s exact UUID from its transcript and launches `codex resume UUID --cd <registered worktree>` with the existing worker settings and inbox.
The explicit `--cd` keeps Codex from showing its modal working-directory selector when the saved session was recorded in another worktree.
It never selects the last conversation by directory.

## Hook trust

A second dialog, "Hooks need review - N hooks are new or changed", appears whenever the machine's `~/.codex/hooks.json` or a project's own `.codex/hooks.json` carries a hook Codex has not persisted trust for.
Its initial selection is "Review hooks", which is neither trusting nor declining.
For the hook-review dialog observed on macOS, Down then Enter selected the acceptance path successfully; inspect the highlighted choice before Enter, because a different dialog or version may have a different ordering.
The captain's standing approval covers the operator's own hooks and Firstmate's, and `../../../bin/fm-startup-dialogs.sh` sends that sequence right after launch, checking that "Trust all and continue" is the selected row before the final Enter.
It leaves the dialog for the operator when the launch directory carries its own `.codex/hooks.json` or `.codex/config.toml` and is not a Firstmate checkout, because those hooks are the project's.
Firstmate does not write Codex's trust store; the answer is given in the dialog like a person would, through a backend that supports arrow keys (verified on tmux; Herdr's arrow key name is not verified, so there the dialog stays for the operator).
Firstmate ship and scout launches preserve the normal hook layers.
The worker notice and approval posture are owned by [`fm-spawn.sh`](../../../../../bin/fm-spawn.sh) ("Codex approval mode"); [runtime verification](../../../../../docs/verification/runtime-backends.md#codex-worker-editing-and-native-repository-skills) records the real editing guard.
The turn-end signal is the `-c notify=` program on the same launch, and Firstmate's hooks in a project's `.codex/hooks.json` are primary-session infrastructure that stands down in a child worktree.
A secondmate is a primary in its own home and keeps its hooks, so hook review there can also require the operator's scoped consent.

## Fresh host-task folders

A projectless host worker starts in a new nonrepository scratch folder, so repository trust reused by later worktrees does not establish approval for that folder.
Inspect directory trust and hook review separately before treating launch as assignment progress; the spawn answers them under the scope rules above and leaves anything outside them for the operator.
Do not prewrite Codex trust records or weaken managed policy to make startup appear ready.

## Skill popup

A `$<skill>` invocation opens a `$` autocomplete popup.
Submitting too fast lets the popup swallow Enter, so the invocation never lands.
`../../../bin/fm-send.sh` gives a leading `$` a 1.2-second settle before the first Enter only when the exact task metadata records `harness=codex`, with the target backend's submit retry as the safety net.
That scope is load-bearing because a leading `$` commonly starts ordinary text such as `$5/month` or `$HOME`.
An explicit `session:window` target has no metadata, so its harness is unknown and uses the non-Codex fast path.
This is why `$no-mistakes` reaches a Codex worker instead of being consumed by the popup.

## Primary integration

The primary integration was verified on 2026-07-08 with codex-cli 0.142.1.
The firstmate primary's `.codex/hooks.json` registers a Stop hook that pipes Codex's payload to `../../../bin/fm-turnend-guard.sh`.
Codex Stop hooks preserve exit status 2 and stderr to block, and expose `stop_hook_active` for the same one-block loop safety used by the guard's default mode.

The Stop payload includes `cwd`, but the tracked hook does not use it to choose the guard executable.
Codex runs the Stop command with process PWD set to the hook-loaded project root, while no `CODEX_PROJECT_DIR`, `CODEX_WORKSPACE_ROOT`, or `CODEX_CWD` root variable is set.
The tracked hook anchors to `pwd -P`, verifies that root is Firstmate-shaped and hook-bearing, and then invokes the guard with the original payload.

Codex's primary watcher protocol is `../../../bin/fm-watch-checkpoint.sh --seconds "${FM_CODEX_WATCH_CHECKPOINT:-180}"`, not `../../../bin/fm-watch-arm.sh`.
Codex cannot reason while a foreground tool call is running, so the checkpoint is deliberately foreground and bounded to return control regularly for user messages and queued notifications.
The [native Stop contract](../../../../../docs/configuration.md#codex-native-supervision) owns the primary launcher, its capability and the native delivery proof.
In a home with `config/supervision-host` and no `config/supervision-host-off` the checkpoint runs the supervision host instead of the watcher, with Claude's print mode as its headless engine, and holds for at least an hour while away; [`supervision-host.md`](../../../../../docs/supervision-host.md) owns the host and that bound.
Codex's PreToolUse watcher-arm seatbelt blocks directly through its project hook.
Its PreToolUse [primary write guard](../../../../../docs/primary-write-guard.md) blocks the same way for shell commands and `apply_patch`; a home updated to a release that adds it gets the hook-review dialog above once, on the operator's next interactive launch.
