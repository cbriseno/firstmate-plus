#!/usr/bin/env bash
# Spawn a direct report: a crewmate in a treehouse worktree, or a
# secondmate in its isolated firstmate home.
# For fresh launches, when dispatch rules declare categories, briefs contain one
#   Dispatch category: <category> line and, if reason_required, a nonempty
#   Dispatch rationale: <reason> line. The resolved harness, model and any
#   declared effort must match that rule. An omitted effort comes from the
#   matching profile or the brief's Dispatch effort; otherwise launch refuses.
#   When the matrix declares diagnosis_scope, the brief also records Dispatch
#   diagnosis scope: bounded|long|ambiguous|not-diagnostic; diagnostic scopes
#   must match the configured category. An older matrix emits a warning.
#   FM_MODEL_CATEGORY_OVERRIDE=1, or --category-override, skips this check; a
#   saved dispatch keeps that bypass.
# Fresh worker launches also require explicit supported model and effort when
# no categorized profile selected them; the same override skips this check.
# Relaunches inherit the recorded profile without revalidating categories.
# For a single worker explicitly ordered during a general pause, prefix the
# invocation with --during-pause. See fm-pause-general.sh --help.
# Usage: fm-spawn.sh <task-id> <project-dir> --mode <no-mistakes|direct-PR|local-only> --yolo <on|off> [--branch-prefix <prefix>] [--base-branch <branch>] [--harness <name>|harness|launch-command] [--model <name>] [--effort <level>] [--backend <name>] [--herdr-resume-lock-wait]
#        fm-spawn.sh <task-id> --host [--path <path>...] [--harness <name>] [--model <name>] [--effort <level>] [--backend <name>]
#          Uses data/<id>/work without Git; paths must match the brief manifest.
#        fm-spawn.sh <task-id> --scout --installation [--harness <name>] [--backend <name>]
#        fm-spawn.sh <task-id> <project-dir> --scout [--base-branch <branch>] [--harness <name>|harness|launch-command] [--model <name>] [--effort <level>] [--backend <name>] [--herdr-resume-lock-wait]
#        fm-spawn.sh <task-id> [<firstmate-home>] [--harness <name>|harness|launch-command] [--model <name>] [--effort <level>] [--backend <name>] --secondmate
#   Fresh local-only ships also accept --local-base-commit <full-sha> (see pooled-worktree base selection below).
#   --mode and --yolo are this task's delivery contract, REQUIRED for every ship
#   spawn and refused on --scout and --secondmate spawns. Firstmate resolves both
#   per task at intake (SUPERVISOR.md section 7); data/projects.md holds the captain's
#   standing posture as context, not as this task's answer, so a spawn never looks
#   the mode up. A ship spawn additionally reads the brief's recorded
#   "Delivery contract: mode=<mode>" line and REFUSES a mismatch, so the worker's
#   instructions and the recorded task delivery cannot drift apart; a brief
#   scaffolded before that line existed warns once and launches on the flag.
#   The project's forge IS read from data/projects.md, because it is the
#   captain's confirmed project fact rather than a per-task choice: a spawn
#   refuses a brief whose `forge=` disagrees with the registered binding in
#   either direction, and refuses --yolo on for a forge=gerrit or
#   forge=external project, where yolo is inactive (bin/fm-project-mode.sh's
#   header carries that decision). A forge=external ship also refuses a missing
#   review tool adapter and an unusable personal backup remote, installs the
#   per-task pre-push guard (bin/fm-git-push-guard.sh) even when the home keeps
#   AI trailers, and records forge=external, backup_remote=, and backup_prefix=
#   in the task metadata for bin/fm-dod-lib.sh's ready-report gate. A
#   registry entry the parser refuses stops the spawn rather than launching on a
#   guessed posture. A
#   ship or scout spawn also refuses leftover `{TASK}` / `{FIRSTMATE_SPEC}`
#   placeholders, an empty Task, an incomplete pair of Task subsections, or a
#   `## Captain's intent` line opening with a Captain label or address.
#   A ship or scout launch adds the Herdr isolation contract to a legacy brief
#   that lacks it, without changing the durable brief. When
#   config/herdr-lifecycle-spawn-guard exists, a host brief naming
#   bin/fm-herdr-lab.sh or a listed Herdr session/server lifecycle command must
#   carry the Herdr isolation contract emitted by bin/fm-brief.sh --herdr-lab;
#   the refusal names the first such match.
#   Every ship or scout spawn renders `launch-brief.md`; for a no-mistakes ship
#   it also carries the current `--intent` contract and the extracted captain
#   intent. A legacy mixed Task is accepted there only under bin/fm-dod-lib.sh's
#   provenance-marking rules; unmarked legacy Tasks stop for migration rather
#   than becoming intent. That library owns the parsing and intent rules. When
#   the explicit mode carries less rigor than the project's standing posture, a
#   loud one-line deviation notice is printed and the spawn continues.
#   no-mistakes-prod-only is a registry policy rather than a task mode and is
#   refused as a flag value.
#   --branch-prefix is the optional prefix selected at intake for this ship's
#   immutable branch, defaulting to "fm/". It must agree with the branch recorded
#   in the brief, and is refused on scouts, secondmates, and relaunches. When the
#   selected branch does not match the project's registered prefix, the spawn
#   prints a one-line deviation notice and continues, because the registered
#   prefix is the captain's standing preference and the brief agreement above
#   already guarantees the worker's instructions match the branch.
#   --base-branch is the optional branch selected at intake for a ship or scout
#   to start from and target instead of origin's default branch. A fresh launch
#   resets its pooled copy to origin/<branch>, refusing when the project has no
#   origin or origin lacks that branch, or when the project's registered forge
#   cannot carry it. It must agree with every Setup "Base branch:" line in the
#   brief (bin/fm-brief.sh --base-branch writes one; other such lines are prose),
#   and a brief with such a line refuses a spawn without the flag. The spawn records it as
#   base_branch= in state/<id>.meta, which a relaunch reuses and later review and
#   cleanup read; it is refused on secondmates and relaunches, and without it
#   nothing changes.
#   Ship/scout launches always put fm-dod-lib.sh's current worker role scope
#   first in the private launch-brief overlay, including the exact task-owned
#   steering inbox. This never rewrites a project's instruction files or a
#   secondmate's charter.
#        fm-spawn.sh <task-id> --relaunch [--harness <name>] [--model <name>] [--effort <level>]
#   --relaunch launches a replacement agent for an EXISTING task into that
#   task's own recorded worktree. A surviving endpoint is reused when its
#   presentation still matches; Herdr restores a recorded projection otherwise. It is
#   the launch half of the control plane (bin/fm-control.sh relaunch), which
#   owns the checkpoint, the progress note, stopping the previous agent, and the
#   transaction; call fm-control rather than this flag directly unless you are
#   deliberately re-launching an already-stopped task. Every identity axis -
#   backend, kind, project or home, worktree, endpoint - comes from the task's
#   validated state/<id>.meta, so --backend, --scout, --secondmate, a project
#   positional, and batch pairs are all refused alongside it; only harness,
#   model, and effort may change, which is what makes a harness switch one
#   ordinary relaunch. On the recorded harness, omitted model and effort reuse
#   their recorded values; explicit values or `default` win, and a harness
#   switch defaults omitted axes. It refuses unless the recorded endpoint is positively
#   agent-free on a backend with a recovery-grade agent-state classifier (tmux
#   or herdr), and clears the previous harness's per-task wiring before arming
#   the new incarnation. Two verdicts are agent-free: a `dead` endpoint is
#   reusable, while an endpoint PROVEN gone is RE-CREATED in the recorded
#   worktree and the republished record rebinds the task to it. That proof is
#   its own step, because a backend's `missing` also covers an endpoint that is
#   merely unreachable from here - and it is only available on HERDR, which must
#   still read the recorded pane as gone once that session's server is running
#   again. A tmux `missing` always refuses: a task record carries no socket
#   identity for its endpoint, so no read here can tell a destroyed window from
#   one on a tmux server this process cannot address. An endpoint that turns out
#   to have survived refuses too. The worktree is reused untouched either way; a
#   rebind is a recovery, never a teardown. Only a crewmate or scout rebinds: a
#   secondmate whose endpoint is gone is respawned by its own owner
#   (`--secondmate`, driven by the session-start liveness sweep).
#   Every fresh ship/scout launch and replacement explicitly enters the recorded
#   worktree immediately before trust setup and brief delivery, and a pre-launch
#   cwd check refuses any endpoint that still reports another copy; a Herdr shell
#   that has drifted out of the recorded worktree is told once to return, and
#   only a shell that will not go refuses.
#   --harness <name> is the explicit per-spawn harness/profile adapter. The old
#   positional harness arg still works for back-compat.
#   --model <name> and --effort <default|low|medium|high|xhigh|max|ultra> are concrete profile
#   axes chosen by firstmate at intake. Fresh workers refuse unsupported axes
#   unless the explicit category override is used; supported axes are threaded
#   into the harness launch. Explicit ultra refuses through
#   bin/fm-harness.sh validate-native-effort on the verified adapters.
#   --backend <name> is the explicit runtime session-provider backend for this
#   exact task only (docs/configuration.md "Runtime backend" owns when that flag
#   is authorized). Without it, the script resolves FM_BACKEND, then
#   config/backend, then runtime auto-detection from the runtime firstmate's
#   environment: $TMUX or HERDR_ENV=1, then tmux.
#   Spawn-capable backends are tmux and Herdr; both use treehouse.
#   codex-app is not a known backend yet; docs/codex-app-backend.md owns that
#   blocked backend contract. Default tmux spawns do not write backend= to meta;
#   absent backend= means tmux.
#   A backend spawn refusal (missing dependency, version gate, unauthenticated
#   socket, or unsupported secondmate mode) is terminal for that selected backend;
#   callers must surface it instead of silently retrying another backend.
#   A herdr crewmate or scout is placed in the exact workspace of the firstmate
#   or secondmate process launching it, resolved from that process's own herdr
#   pane rather than from a workspace label (herdr enforces no label uniqueness,
#   so a label cannot tell two "firstmate" workspaces apart). A claimed parent
#   identity that is unreadable, contradictory, stale, or from another herdr
#   session stops the spawn before any worker endpoint exists. A launcher
#   outside herdr has no workspace to inherit and uses this home's own labeled
#   workspace, which must then match exactly one. --secondmate is the deliberate
#   exception: it stands up that secondmate home's own workspace.
#   Herdr additionally uses a presentation-only layout by default when the
#   selected client and running server meet the Herdr 0.8.0 floor. The local
#   config/herdr-presentation-spaces file can say off to disable it or on to
#   opt in below that floor; an empty file remains the historical opt-in form.
#   A clean fresh task first writes state/<id>.herdr-presentation atomically,
#   then creates a disposable
#   workspace containing only the ordinary task pane. A successful clean create
#   upgrades its attempt journal with exact home, session, workspace, tab, pane,
#   parent, and label bindings. On a same-identity restart, that complete binding
#   plus authoritative metadata may replace one exact agent-free husk in place.
#   The journal, visible token, and labels alone are never endpoint or ownership
#   authority, and every ambiguous recovery stays on the flat fallback after
#   duplicate-agent risk is independently absent. Treehouse allocation and task
#   metadata are unchanged.
#   A clean projected create and an exact resume both hold the one
#   session-scoped presentation-order lock (keyed by named session plus
#   canonical socket, outside any home's state/) through launch handoff.
#   On contention a create makes one bounded attempt and falls back to the
#   ordinary flat layout before any projection mutation. A resume refuses by
#   default on the same contention (it does not degrade flat; a concurrent
#   resume is a hard failure). Pass --herdr-resume-lock-wait to opt that
#   resume into waiting for the lock instead, so two concurrent recoveries
#   can serialize and each still replace its own exact husk. The flag acts
#   only on that fresh ship or scout spawn path: --relaunch reuses the
#   recorded endpoint without taking this lock, so the flag has no effect
#   there, and a secondmate spawn never projects. Unbounded
#   blocking on a third-party session lock is never the default. The exact
#   response-derived new workspace is inserted immediately after its owning
#   parent (firstmate or 2ndmate-<id>) contiguous child block. Ordering never
#   authorizes lifecycle cleanup, and any unavailable, ambiguous, or failed
#   move warns while the spawn continues.
#   Every projected create, prune, and move captures and verifies the named
#   session's exact active workspace and tab. A detected focus change restores
#   only that exact tab id; an ambiguous pre-operation snapshot refuses the
#   focus-sensitive presentation mutation.
#   Every single-task invocation holds one task-id-scoped lock across backend
#   creation through metadata publication, so concurrent same-id spawns serialize
#   even when they select different backends. A fresh spawn first takes the
#   per-home task-set lock. Submit independent ready workers as separate
#   fm-spawn.sh tool calls, which may run concurrently. An ordinary queued ship or scout
#   contending with another spawn saves its dispatch and returns 75 for replay
#   in work order by the watcher. Automatic dispatch keeps its managed retry.
#   Direct contention reports the recorded operation, PID and lock age
#   without showing command arguments. Launch helpers never consume a
#   calling process's input pipe. Forced teardown and unknown holders
#   still refuse. --relaunch is exempt
#   because the existing task's control lock covers it.
#   A fresh Treehouse-backed spawn also takes the project-identity lock in the local
#   root Firstmate home's state directory to reconcile existing reservations, then
#   releases it during Treehouse acquisition and reacquires it before claiming the
#   acquired slot and publishing task metadata. Treehouse keeps the acquired slot
#   busy through the foreground shell. Teardown holds the same lock while proving
#   and returning a slot. Under that lock spawn writes the owner claim, which is
#   what lets teardown leave a slot reassigned since untouched; bin/fm-wake-lib.sh
#   owns the claim and bin/fm-teardown.sh owns what it protects. A slot that
#   cannot be claimed refuses the spawn rather than launching a worker whose slot
#   could later be released out from under its successor. A spawn that aborts
#   while it still holds the allocation lock drops its own claim; an abort after
#   metadata publication has released that lock leaves the claim in place, and
#   the next spawn's claim replaces it.
#   The local root is whatever bin/fm-wake-lib.sh's
#   fm_firstmate_root_home resolves, so a home seeded from another machine anchors
#   that lock itself rather than failing to resolve one;
#   manual contention refuses; automatic dispatch records the held lock and
#   exits 76 so a managed job retries without blocking the watcher.
#   Project capacity: when this machine declares how many workers a project
#   admits at once (config/project-capacity; bin/fm-project-capacity-lib.sh owns
#   the declaration, what holds a place, and the race argument), a fresh ship or
#   scout spawn counts the places already held while holding that same
#   project-identity lock - taken on every backend whenever the declaration caps
#   any project, because an uncapped clone's worker still holds a
#   place for a capped clone of the same origin - and rechecks after acquiring
#   a slot before holding it through metadata publication. A spawn that finds
#   every place held prints one `deferred:` line and exits 75 before any brief
#   render, endpoint, worktree, record, or backlog move exists, so the task stays
#   exactly as queued as it was; an unreadable declaration refuses with exit 1.
#   A batch reports such a pair as `batch: DEFERRED` and exits 75 when nothing
#   else failed. A relaunch and a --secondmate spawn are never counted against
#   project capacity. Fresh ships and scouts also consult fm-capacity.sh --admit
#   with the task brief under the home task-set lock before creating launch resources.
#   With lane capacity configured, that lock stays held until launch submission
#   and publication of its time for the next capacity check.
#   That script owns the optional lane ceiling and live resource verdict; exit 75
#   keeps the item queued, while invalid configuration remains an error.
#   Fresh native Codex ships and scouts also defer while quota-axi reports
#   the account-wide weekly window ahead of pace. The check uses one bounded
#   Codex JSON read and tolerates absent or unmeasurable pace. It never changes
#   the selected profile. The watcher retries paced work on the quota cadence.
#   Capacity and explicit task-set deferrals write state/<id>.spawn-deferred:
#   the absolute project path on line 1, then the invocation's arguments
#   separated by NUL. A working-directory-relative project argument is made
#   absolute for replay of a task-set deferral. The cause is stored beside it
#   in state/<id>.spawn-deferred.reason. The watcher
#   rechecks admission in the current work order, refreshes that cause while
#   home admission stays closed, and, when both limits allow dispatch and the
#   task is still ready with a brief, reruns this script with those arguments
#   and queues one `check: capacity available:` wake naming the launch or its
#   failure; another deferral rewrites the marker and its cause. A replay whose
#   profile the current matrix no longer lists under the brief's category takes
#   the profile fm-autodispatch.sh --profile selects now and says so in that
#   wake; a dispatch saved with the category bypass launches as saved. It retires the
#   reminder and its cause when the task already has metadata;
#   spawning still owns the locked admission verdict.
#   Batch pairs run one at a time, rereading capacity after the previous spawn
#   has published its record. Host tasks retain their separate admission path.
#   With no harness arg, a crewmate/scout spawn resolves the CREW harness only when
#   config/crew-dispatch.json is absent. When that file exists, crewmate/scout
#   spawns require an explicit harness so firstmate cannot silently skip dispatch
#   profile consultation. A --secondmate spawn is exempt and resolves the SECONDMATE
#   harness (config/secondmate-harness -> config/crew-harness -> own), so the
#   secondmate-vs-crewmate split is DURABLE across every respawn (recovery,
#   /updatefirstmate, restart). A bare adapter name (claude|codex)
#   overrides it for this spawn (either kind). A non-flag string containing
#   whitespace is treated as a RAW launch command - the escape hatch for verifying
#   new adapters.
#   config/secondmate-harness may also carry an optional model and effort as extra
#   whitespace-separated tokens ("<harness> [<model>] [<effort>]"). For a
#   --secondmate spawn, those tokens apply only when this spawn also resolves its
#   harness from config/secondmate-harness. An explicit per-spawn --harness,
#   positional harness arg, or raw launch command starts with clean model/effort
#   defaults unless the caller also passes explicit --model/--effort flags. When
#   the file governs the spawn, its model/effort tokens are re-resolved on every
#   respawn exactly like the harness axis, and explicit --model/--effort flags
#   still win over the file's tokens.
#   A --secondmate spawn also propagates the primary's declared inherited local
#   material, so the secondmate's OWN crewmates inherit primary config and the
#   secondmate receives the primary's read-only shared captain-preference file
#   (fm-config-inherit-lib.sh). A successful launch clears pending inherited
#   config reread generations because the new agent reads the converged files.
#   --scout records kind=scout in the task's meta (report deliverable, scratch worktree;
#   see SUPERVISOR.md task lifecycle); --secondmate records kind=secondmate and launches in a
#   provisioned firstmate home; the default is kind=ship.
#   Before a secondmate launch, the home is fast-forwarded to the primary's
#   default-branch commit when safe: directly for a local home, or through the
#   configured host for a remote home. Skipped syncs warn and launch unchanged.
#   Ship/scout spawns refuse to launch unless the resolved task path is a real
#   git worktree root distinct from both the spawning project and its repository's
#   primary checkout, including when the spawning project is a linked worktree.
#   On the backends that discover that path by reading the task pane's own cwd,
#   the same isolation test screens every read: a pane still showing the project
#   or the repository primary while `treehouse get` prepares the slot is waited
#   out as a transient rather than adopted and then refused, so a home that is
#   itself a linked worktree of the project repository still launches. A pane
#   that never reaches an isolated worktree refuses at the end of that wait,
#   naming the last path seen and why it was rejected.
#   The initial 60 polls extend while Treehouse is in the task terminal's
#   foreground process group. Progress prints every 15 polls or 30 seconds.
#   FM_SPAWN_TREEHOUSE_WAIT_SECONDS bounds each acquisition loop (default
#   600). A timeout refuses the launch without adopting an unverified copy.
#   That placement is proven only at launch. Every ship or scout pane therefore
#   also receives `export FM_TASK_ID=<task-id>` before the launch command, on
#   the same channel as GOTMPDIR, and bin/fm-test-run.sh refuses to execute the
#   behavior suite from the repository primary checkout while that marker is
#   set (its header owns the refusal). A secondmate runs in its own home and is
#   not marked.
#   Only after this isolation check, every fresh ship or scout requires a clean
#   task worktree. When an origin configuration is detected, spawn fetches it,
#   resolves the current remote default branch (or uses --base-branch, described
#   above), and resets to its tip. A local-only ship, or a scout of a project the
#   registry marks local-only, resets instead to the local branch of that name
#   whenever it exists and no --base-branch was given, because local-only work
#   lands on that local branch (bin/fm-merge-local.sh) and never reaches the
#   remote. When that local branch does not contain the fetched tip (it is behind
#   or has diverged), spawn still starts from it and warns, naming both heads,
#   that upstream commits are not included until the operator syncs the two.
#   For a fresh local-only ship, --local-base-commit starts from the full
#   commit ID without fetching origin. It must match the existing task branch
#   or, for a new branch, the local default branch. A deferred launch rechecks
#   the pin; for a new branch it follows the default branch forward when the pin
#   is an ancestor of its current tip. Only clean linked worktrees of the
#   spawning project qualify.
#   A conservative close records the saved branch and tip. A new dispatch
#   binds its clean linked worktree to that exact local branch before starting
#   the worker, skipping the ordinary base refresh. Missing or moved saved
#   refs refuse the dispatch. A relaunch keeps its existing copy and edits.
#   When no origin is detected and no pin was requested, spawn skips that remote freshness check and launches from the
#   clean worktree's current HEAD. Relaunch reuses the recorded worktree without
#   fetching or resetting its base. An unreachable detected origin, unresolved
#   default branch, or non-clean worktree refuses a fresh spawn rather than
#   risking a PR based on stale history or discarding local work.
#   A slot whose only deviation is a stale submodule gitlink is refused by that
#   same clean check, but is reported as a stale checkout naming each submodule
#   and both pins; nothing is converged or removed, and no remedy is suggested.
#   That report is only reached when each submodule's checked-out commit is
#   already contained in one of its remotes, so a submodule carrying an unpushed
#   commit keeps the conservative uncommitted-work refusal instead. That
#   containment test reads local refs only and never fetches, so this gate stays
#   usable offline; a stale remote-tracking ref can therefore make an unpushed
#   commit look contained, which is exactly why no remedy command is printed.
# Batch dispatch: pass one or more `id=repo` pairs instead of a single <id> <project>, e.g.
#     fm-spawn.sh fix-a-k3=projects/foo add-b-q7=projects/bar [--scout]
#   Each pair re-execs this script in single-task mode, so the single path stays the only
#   source of truth; shared --scout/--harness/--model/--effort/--backend/--mode/--yolo
#   applies to every pair. A ship batch therefore carries one delivery contract, and each
#   pair still checks it against its own brief; a batch spanning modes is two invocations.
#   If config/crew-dispatch.json exists, shared --harness is required for crewmate
#   and scout batches. The loop lives here, in bash, so callers never hand-write a
#   multi-task shell loop (the tool shell is zsh, which does not word-split unquoted
#   $vars and silently breaks ad-hoc `for ... in $pairs` loops).
# Launch delivery:
#   Every harness and backend receives its complete launch command from a
#   never-reused 0600 file in a 0700 home-scoped task namespace under /tmp, while
#   the pane receives only a short source line.
#   This keeps commands beyond the terminal's roughly 1,024-byte input boundary
#   intact, prevents a delayed source line from being rebound by a relaunch, and
#   prevents equal task ids in different Firstmate homes from sharing a file.
#   Spawn refuses an unsafe pre-existing task temp root or launch namespace, and
#   task teardown removes only the current home's launch namespace.
# Launch environment (config/launch-env-allowlist):
#   Absent means unchanged ambient inheritance. A present readable regular file
#   opts every launch (ship, scout, secondmate, raw command, and relaunch) into
#   /usr/bin/env -i followed by /bin/sh -c of the existing launch command.
#   Each line is one POSIX environment name, never a value or shell expression;
#   blank lines and lines beginning with # are ignored. Invalid input refuses
#   before launch, as do path inspection errors such as inaccessible config
#   directories. An empty file retains only the operational floor below.
#   Names are read once per spawn; values
#   are expanded in the destination pane, not copied from the invoking process
#   or written into the launch text.
#   Unset names stay unset and empty values stay empty.
#   The fixed operational floor is HOME PATH USER LOGNAME SHELL TERM COLORTERM
#   LANG LC_ALL LC_CTYPE TMPDIR TMP TEMP GOTMPDIR, plus backend identity/routing:
#   TMUX TMUX_PANE HERDR_ENV HERDR_SESSION HERDR_SOCKET_PATH HERDR_PANE_ID
#   TERM_PROGRAM
#   plus the task
#   marker FM_TASK_ID that ship and scout panes receive above, plus the
#   compact-adviser kill switch COMPACT_ADVISER_DISABLE, which the floor also
#   pins to 1 with a literal assignment so it survives the cleared environment
#   even on a host that never had it set.
#   An enabled task trace also retains TRACEPARENT. Explicit Firstmate launch
#   assignments still apply inside the filtered environment, including the
#   FM_TASK_INBOX export every launch carries (the absolute state/<id>.inbox
#   path the steering doorbell names). Raw commands must
#   be POSIX sh compatible under this opt-in; the absent-file path is unchanged.
#   This is an exec environment boundary, not a sandbox for the pane's startup
#   shell, credential files, same-user processes, or later shell initialization.
#   See docs/configuration.md for provider/Git setup and supported limits.
# Claude permission mode (config/claude-permission-mode):
#   One token selecting the permission flag every claude launch (ship, scout,
#   secondmate, and relaunch) carries. Absent or `bypass` selects
#   `--dangerously-skip-permissions`; `auto` selects `--permission-mode auto`,
#   the model-reviewed remedy for managed machines. Every other part of the claude launch
#   is unchanged. The token is the file's whitespace-trimmed content; any other
#   value, or an unreadable file, refuses the spawn before any endpoint,
#   worktree, or record exists and names the accepted values. The file is read
#   on every spawn and relaunch, so a change reaches the next launch without a
#   restart, and it is inherited into secondmate homes (bin/fm-config-inherit-lib.sh).
# Codex approval mode (config/codex-approval-mode):
#   One whitespace-trimmed token: absent or `bypass` selects
#   --dangerously-bypass-approvals-and-sandbox; `approve-for-me` selects
#   --approve-for-me, with model-reviewed approvals in workspace-write.
#   Any other value or unreadable file refuses before mutation, like the Claude
#   file. Both files apply to ships, scouts, secondmates, and relaunches.
#   Worker native skill-root registration and its editable Unsupported fallback
#   are owned by fm-codex-activity.py; approval and sandbox flags stay configured.
#   bin/fm-approval-failover.sh owns captain-approved durable failover after
#   firstmate observes a bypass approval prompt or policy refusal; no polling.
# Worker tool exclusions:
#   docs/configuration.md "Worker tool exclusions" owns config/crew-exclude-tools
#   and its operator contract. Resolve it with bin/fm-exclude-tools-lib.sh
#   before provisioning.
# Worker account pin (config/claude-account):
#   bin/fm-worker-account-lib.sh owns parsing, sign-in checks, and the credential
#   variables a pinned Claude launch sheds. The pin is recorded as account=.
#   Per-secondmate pins live under config/secondmate-accounts/<id>/claude-account;
#   pins are never inherited and remote per-mate overrides refuse locally.
#   Launch templates live in launch_template() below; placeholders replaced before launch:
#     __BRIEF__    absolute path to data/<task-id>/brief.md
#     __WORKERCONTRACT__ quoted path to the code root's worker/AGENTS.md
#     __CLAUDEPERMFLAG__ the claude permission flag selected by config/claude-permission-mode
#     __CLAUDEADDDIRS__ quoted --add-dir flags granting exactly this task's
#                  Firstmate channel directories (claude_add_dirs_flag below;
#                  supplies its own trailing space, empty never used)
#     __CLAUDESETTINGS__ the quoted path to the firstmate-owned
#                  state/<task-id>.claude-settings.json passed to Claude
#     __TURNEND__  absolute path to state/<task-id>.turn-ended (for harnesses whose
#                  turn-end signal rides the launch command, e.g. codex -c notify=[...])
#     __OPINPUT__   absolute path to the canonical operational-input encoder
#     __BRIEFDOORBELL__ quoted printable doorbell naming the launch-brief record this
#                  script published into the receiving home's operational inbox
#     __WORKTREE__  absolute path to the task worktree
# Verified per-harness turn-end hooks are installed automatically where enabled; some live outside the worktree.
# A --secondmate launch arms the same semantic busy contract (bin/fm-busy-lib.sh) in THIS
# parent home for Claude so the parent's active-turn gate can read its busy
# verdict. Its completed turns stay in its own home. Raw Claude launches carry
# no --settings flag, so they retire an earlier arm and classify unknown.
# A claude secondmate gets no Stop busy hook; its home's tracked Stop guard is its
# only Stop writer, through the .fm-busy-stop pointer in that home. A home whose
# guard predates that pointer keeps the ordinary Stop idle hook instead.
# Unless config/keep-ai-trailers is present, every claude launch carries the
# attribution-off policy in its per-launch --settings JSON, so a spawned worker
# never writes a Co-Authored-By trailer, Claude-Session link, or generated-with
# line into a commit or PR body; launch_template() below owns the reason it
# cannot come from the captain's own settings.
# Cursor and the other non-Claude runtimes have no equivalent per-launch
# settings overlay: Cursor injects a Co-Authored-By trailer at the tooling
# layer after the worker types a clean message, and a per-machine
# ~/.cursor/cli-config.json attribution-off is not durable (it does not travel
# with this repo, defaults back to on when unset, and only feeds the CLI's
# request to the server, so it suppresses the trailer rather than preventing
# it). Unless config/keep-ai-trailers is present, every spawn installs
# state/<id>.git-hooks as an appended GIT_CONFIG core.hooksPath entry for the pane, so git
# commit-msg strips known AI trailers at the commit object for every launched
# runtime, Claude included as defense in depth. bin/fm-git-strip-ai-trailers.sh
# owns the identities, the hook install, and chaining the repository git is
# actually running in so a project husky hook still runs. Author identity is
# not rewritten. External-review push guards remain installed under
# config/keep-ai-trailers; that flag controls stripping only.
# Publishing the record and moving this home's backlog item to In flight are one
# step, not two: bin/fm-backlog-transition-lib.sh owns that invariant, and this
# script performs the transition under the task's own meta lock before it reports
# success. A ship or scout dispatch therefore REFUSES up front, before any
# endpoint, worktree, or record exists, unless the home's backlog has an
# unheld, unblocked Queued or In flight item for the id; a transition that fails
# after publication removes the record it just wrote rather than leaving a
# worker the backlog does not own. A relaunch re-reads the row instead of
# re-running the transition, so an eligible In-flight item is left untouched.
# The transition is
# skipped entirely for --secondmate spawns (persistent agents are not work
# items), on a config/backlog-backend=manual home, and in a markdown home that
# keeps no data/backlog.md. A configured non-markdown adapter remains
# active without a markdown file; any active automatic backend without
# compatible tasks-axi refuses before creating lifecycle state.
# A fresh ship spawn whose project's registry entry links install=<project>
# also queues that installation's follow-up item, blocked until this task
# lands, in the same up-front window, and refuses when it cannot
# (bin/fm-install-followup.sh `ensure` owns the item).
# On success prints: spawned <id> harness=<name> kind=<ship|scout|host|secondmate> [mode=<mode> yolo=<on|off>] window=<backend-target> worktree=<path>
# A ship task records the explicit mode/yolo it was passed; a secondmate spawn records
# mode=secondmate, yolo=off, home=, and projects=; a scout records neither, and both the
# success line and state/<id>.meta omit them.
# Every fresh spawn or relaunch records a new spawn_gen= incarnation token so durable
# consumers can distinguish a replacement worker that reuses the same task id.
# spawned_at= records that attempt's original UTC second and status_start_bytes=
# its existing status-log byte boundary, including for same-second replacements.
# Missing historical fields stay unknown; snapshot reads never backfill them.
# When the home session's frozen trace-context decision is enabled (see
# docs/configuration.md and bin/fm-trace-context-lib.sh), the meta also records
# one W3C traceparent= carrier, the same value injected into the pane as
# TRACEPARENT; the default-off path writes neither, leaving the generated meta
# and launch environment unchanged.
#   --traceparent <carrier> delivers a carrier that a REMOTE parent already
#   resolved and will record, instead of resolving one from this home's frozen
#   decision. It is accepted only for --secondmate spawns, only as a strictly
#   validated W3C traceparent, and exists because a remote secondmate's task
#   identity is owned by the parent home that holds its task metadata, while the
#   pane export happens on the remote host (bin/fm-remote-secondmate-control.sh).
#   Local spawns never pass it and resolve their own carrier exactly as before.
# Every repository worker launch pins public user.name/user.email locally from
# the project configuration, falling back to the home (fm-git-identity.sh).
# FM_SPAWN_EXTENSION is an optional trusted shell file, empty by default.
# It may define fm_spawn_extension for publisher-check, git-hook-args and launch.
# git-hook-args may append to strip_args; launch may update LAUNCH.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-platform-lib.sh
. "$SCRIPT_DIR/fm-platform-lib.sh"
fm_platform_require || exit 2

usage() {
  # The whole leading comment block, ending at the first line that is not a
  # comment. Derived rather than a fixed line range, which silently truncated
  # this help mid-sentence every time the header above grew.
  sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'
}

case "${1:-}" in
-h | --help)
  usage
  exit 0
  ;;
esac

FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"

fm_spawn_extension() { :; }
if [ -n "${FM_SPAWN_EXTENSION:-}" ]; then
  # shellcheck source=/dev/null
  . "$FM_SPAWN_EXTENSION"
fi

# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
. "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-preserved-branch-lib.sh
. "$SCRIPT_DIR/fm-preserved-branch-lib.sh"

resolve_directory_input() {
  local name=$1 path=$2 resolved raw_bytes
  raw_bytes=$(fm_backlog_bytes_of_string "$path") || return 1
  if ! fm_backlog_control_bytes_valid 0 "$raw_bytes"; then
    echo "error: $name directory contains an invalid control byte" >&2
    return 1
  fi
  case "$path" in
  /*)
    printf '%s\n' "$path"
    return 0
    ;;
  esac
  resolved=$(CDPATH='' cd -- "$path" 2>/dev/null && pwd -P) || {
    echo "error: $name directory cannot be resolved: $path" >&2
    return 1
  }
  printf '%s\n' "$resolved"
}

FM_HOME=$(resolve_directory_input FM_HOME "$FM_HOME") || exit 1
if [ -n "${FM_STATE_OVERRIDE:-}" ]; then
  FM_STATE_OVERRIDE=$(resolve_directory_input FM_STATE_OVERRIDE "$FM_STATE_OVERRIDE") || exit 1
fi
if [ -n "${FM_DATA_OVERRIDE:-}" ]; then
  FM_DATA_OVERRIDE=$(resolve_directory_input FM_DATA_OVERRIDE "$FM_DATA_OVERRIDE") || exit 1
fi
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
PROJECTS="${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
# shellcheck source=bin/fm-config-inherit-lib.sh
. "$SCRIPT_DIR/fm-config-inherit-lib.sh"
# shellcheck source=bin/fm-dispatch-matrix-lib.sh
. "$SCRIPT_DIR/fm-dispatch-matrix-lib.sh"
# shellcheck source=bin/fm-exclude-tools-lib.sh
. "$SCRIPT_DIR/fm-exclude-tools-lib.sh"
if ! LAUNCH_ENV_ENABLED=$(fm_config_source_present "$CONFIG/launch-env-allowlist"); then
  exit 1
fi
LAUNCH_ENV_NAMES=
if [ "$LAUNCH_ENV_ENABLED" = 1 ]; then
  if [ ! -f "$CONFIG/launch-env-allowlist" ] || [ ! -r "$CONFIG/launch-env-allowlist" ]; then
    echo "error: config/launch-env-allowlist must be a readable regular file" >&2
    exit 1
  fi
  if ! LAUNCH_ENV_NAMES=$(jq -Rrs '
    split("\n") | map(select(. != "" and (startswith("#") | not))) |
    if all(.[]; test("^[A-Za-z_][A-Za-z0-9_]*$")) then .[]
    else error("expected environment names only") end
  ' "$CONFIG/launch-env-allowlist" 2>/dev/null); then
    echo "error: config/launch-env-allowlist must contain one environment name per line, blank lines, or # comments" >&2
    exit 1
  fi
fi
# config/claude-permission-mode (header above): resolved once per spawn or
# relaunch, before any mutation, so a malformed file refuses instead of
# launching a worker on a permission posture the captain did not choose.
if ! CLAUDE_PERM_PRESENT=$(fm_config_source_present "$CONFIG/claude-permission-mode"); then
  exit 1
fi
CLAUDE_PERMISSION_MODE=bypass
if [ "$CLAUDE_PERM_PRESENT" = 1 ]; then
  if [ ! -f "$CONFIG/claude-permission-mode" ] || [ ! -r "$CONFIG/claude-permission-mode" ]; then
    echo "error: config/claude-permission-mode must be a readable regular file holding one of: bypass, auto" >&2
    exit 1
  fi
  CLAUDE_PERMISSION_MODE=$(tr -d '[:space:]' <"$CONFIG/claude-permission-mode" || true)
  case "$CLAUDE_PERMISSION_MODE" in
  bypass | auto) ;;
  *)
    echo "error: config/claude-permission-mode holds '$CLAUDE_PERMISSION_MODE'; accepted values are: bypass (--dangerously-skip-permissions, the default when the file is absent), auto (--permission-mode auto)" >&2
    exit 1
    ;;
  esac
fi
case "$CLAUDE_PERMISSION_MODE" in
auto) CLAUDE_PERM_FLAG='--permission-mode auto' ;;
*) CLAUDE_PERM_FLAG='--dangerously-skip-permissions' ;;
esac
if ! CODEX_APPROVAL_PRESENT=$(fm_config_source_present "$CONFIG/codex-approval-mode"); then
  exit 1
fi
CODEX_APPROVAL_MODE=bypass
if [ "$CODEX_APPROVAL_PRESENT" = 1 ]; then
  if [ ! -f "$CONFIG/codex-approval-mode" ] || [ ! -r "$CONFIG/codex-approval-mode" ]; then
    echo "error: config/codex-approval-mode must be a readable regular file holding one of: bypass, approve-for-me" >&2
    exit 1
  fi
  if ! CODEX_APPROVAL_MODE=$(perl -0777 -pe 's/\A\s+|\s+\z//g' <"$CONFIG/codex-approval-mode"); then
    echo 'error: could not read config/codex-approval-mode' >&2
    exit 1
  fi
  case "$CODEX_APPROVAL_MODE" in
    bypass | approve-for-me) ;;
    *)
      echo "error: config/codex-approval-mode holds '$CODEX_APPROVAL_MODE'; accepted values are: bypass (the default), approve-for-me" >&2
      exit 1
      ;;
  esac
fi
case "$CODEX_APPROVAL_MODE" in
  approve-for-me) CODEX_APPROVAL_FLAG='--approve-for-me' ;;
  *) CODEX_APPROVAL_FLAG='--dangerously-bypass-approvals-and-sandbox' ;;
esac
# config/lavish-axi-host is the primary-owned per-machine address for the
# shared Lavish server. Read it once per launch and refuse malformed values so
# every worker reaches the same server instead of starting a second one.
if ! LAVISH_AXI_HOST_CONFIG_PRESENT=$(fm_config_source_present "$CONFIG/lavish-axi-host"); then
  exit 1
fi
if [ "$LAVISH_AXI_HOST_CONFIG_PRESENT" = 1 ]; then
  if [ ! -f "$CONFIG/lavish-axi-host" ] || [ ! -r "$CONFIG/lavish-axi-host" ]; then
    echo "error: config/lavish-axi-host must be a readable regular file" >&2
    exit 1
  fi
  LAVISH_AXI_HOST=$(cat "$CONFIG/lavish-axi-host") || exit 1
  case "$LAVISH_AXI_HOST" in
    ''|*[[:space:][:cntrl:]]*)
      echo "error: config/lavish-axi-host must contain one non-empty address without whitespace" >&2
      exit 1
      ;;
  esac
fi
if ! KEEP_AI_TRAILERS=$(fm_config_source_present "$CONFIG/keep-ai-trailers"); then
  exit 1
fi
# Set by the forge agreement below for a forge=external ship.
EXTERNAL_REVIEW=0
EXTERNAL_BACKUP_REMOTE=
EXTERNAL_BACKUP_PREFIX=
SUB_HOME_MARKER=".fm-secondmate-home"
if [ -e "$STATE" ] || [ -L "$STATE" ]; then
  fm_backlog_directory_present "$STATE" "state directory" || {
    echo "error: spawn refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
    exit 1
  }
fi
# shellcheck source=bin/fm-ff-lib.sh
. "$SCRIPT_DIR/fm-ff-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
fm_backlog_directory_present "$STATE" "state directory" || {
  echo "error: spawn refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
  exit 1
}
# shellcheck source=bin/fm-secondmate-nudge-lib.sh
. "$SCRIPT_DIR/fm-secondmate-nudge-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$SCRIPT_DIR/fm-control-lib.sh"
# shellcheck source=bin/fm-gate-refuse-lib.sh
. "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"
# shellcheck source=bin/fm-role-lib.sh
. "$SCRIPT_DIR/fm-role-lib.sh"
# shellcheck source=bin/fm-trace-context-lib.sh
. "$SCRIPT_DIR/fm-trace-context-lib.sh"
# shellcheck source=bin/fm-remote-readiness-lib.sh
. "$SCRIPT_DIR/fm-remote-readiness-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-project-capacity-lib.sh
. "$SCRIPT_DIR/fm-project-capacity-lib.sh"
# shellcheck source=bin/fm-worker-account-lib.sh
. "$SCRIPT_DIR/fm-worker-account-lib.sh"
# Fail closed before any fleet mutation: a no-mistakes gate agent must never spawn
# a direct report (see bin/fm-gate-refuse-lib.sh).
fm_refuse_if_gate_agent
# Install the notice before parsing so a rejected background call remains
# visible even when the caller redirected both streams. Never queue arguments.
# shellcheck source=bin/fm-spawn-cleanup-lib.sh
. "$SCRIPT_DIR/fm-spawn-cleanup-lib.sh"
SPAWN_NOTICE_ID=${1:-}
if [ "$SPAWN_NOTICE_ID" = --during-pause ]; then SPAWN_NOTICE_ID=${2:-}; fi
case "$SPAWN_NOTICE_ID" in ''|-*|*[!a-zA-Z0-9_.-]*) SPAWN_NOTICE_ID=dispatch ;; esac
SPAWN_CLEANUP_READY=0
trap 'spawn_finish "$?"' EXIT
# Skip the watcher guard when re-exec'd for one pair of a batch (FM_SPAWN_NO_GUARD is
# set by the batch loop below), so the guard runs once for the batch, not once per pair.
[ -n "${FM_SPAWN_NO_GUARD:-}" ] || "$FM_ROOT/bin/fm-guard.sh" || true
# shellcheck source=bin/fm-host-task-lib.sh
. "$SCRIPT_DIR/fm-host-task-lib.sh"

# shellcheck source=bin/fm-dispatch-wait-lib.sh
. "$SCRIPT_DIR/fm-dispatch-wait-lib.sh"
# shellcheck source=bin/fm-quota-axi-lib.sh
. "$SCRIPT_DIR/fm-quota-axi-lib.sh"

fm_spawn_permission_wait() {  # <fact> <reason>
  local marker="$STATE/$ID.spawn-deferred"
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    [ -f "$marker" ] && [ ! -L "$marker" ] &&
      { printf '%s\n' "$PROJ_ABS"; printf '%s\0' "${SPAWN_ARGS[@]}"; } | cmp -s "$marker" - || return 0
  elif [ "${FM_AUTODISPATCH:-0}" != 1 ]; then
    return 0
  else
    fm_dispatch_wait_save_request "$ID" "$PROJ_ABS" "${SPAWN_ARGS[@]}" || return 1
  fi
  fm_dispatch_wait_record "$ID" permission "$1" "$2"
}
# shellcheck source=bin/fm-spawn-argv-lib.sh
. "$SCRIPT_DIR/fm-spawn-argv-lib.sh"
# The exact single-task invocation, replayed by the watcher after a deferral.
DURING_PAUSE=0
if [ "${1:-}" = --during-pause ]; then DURING_PAUSE=1; shift; fi
SPAWN_ARGS=("$@")
fm_spawn_parse_arguments "$@"
# An explicit bypass of the dispatch matrix is part of the order, so it travels
# with the arguments a deferral saves.
if [ "$CATEGORY_OVERRIDE" = 1 ]; then
  FM_MODEL_CATEGORY_OVERRIDE=1
elif [ "${FM_MODEL_CATEGORY_OVERRIDE:-0}" = 1 ]; then
  SPAWN_ARGS+=(--category-override)
fi

# shellcheck source=bin/fm-spawn-remote-lib.sh
. "$SCRIPT_DIR/fm-spawn-remote-lib.sh"

BACKEND=
HERDR_PROJECTION_ABORT_CLEANUP=0
HERDR_PROJECTION_ABORT_SESSION=
HERDR_PROJECTION_ABORT_TASK_PANE=
HERDR_PROJECTION_ABORT_SEEDED_PANE=
HERDR_PRESENTATION_ORDER_LOCK=
HERDR_PRESENTATION_ORDER_LOCK_HELD=0
SPAWN_TASK_LOCK=
SPAWN_TASK_LOCK_HELD=0
SPAWN_CONTROL_LOCK=
SPAWN_CONTROL_LOCK_HELD=0
SPAWN_CONTROL_PARENT=0
SPAWN_META_TMP=
BRIEF_DRAFT=
BRIEF_SOURCE_DRAFT=
BRIEF_READ_SCOPE=
SPAWN_META_LOCK=
SPAWN_META_LOCK_HELD=0
SPAWN_META_PUBLISH_STARTED=0
SPAWN_FRESH_COMMIT_PENDING=0
SPAWN_TASK_SET_LOCK=
SPAWN_TASK_SET_LOCK_HELD=0
SPAWN_TREEHOUSE_PROJECT_LOCK=
SPAWN_TREEHOUSE_PROJECT_LOCK_HELD=0
SPAWN_TREEHOUSE_REFUSAL=
SPAWN_SLOT_CLAIMED=0
SPAWN_SLOT_LEASED=0
RELAUNCH_REPLACEMENT_PENDING=0
RELAUNCH_REPLACEMENT_BUSY_GEN=
RELAUNCH_REPLACEMENT_HARNESS=
RELAUNCH_REPLACEMENT_STATE=
RELAUNCH_REPLACEMENT_WT=
CONFIG_INHERIT_LOCK=
CONFIG_INHERIT_LOCK_HELD=0
GIT_HOOKS_DIR=
SPAWN_LAUNCH_SENT=0
SPAWN_LAUNCH_ATTEMPT=
SPAWN_WORK_COMMITTED=0
SPAWN_ENDPOINT_CLOSED=0
SPAWN_ENDPOINT_CREATED=0

SPAWN_CLEANUP_READY=1

# One lock per live Herdr session/socket, shared across all homes. <session>
# is required so secondmate and primary spawns serialize against the same
# session without writing any other home's state directory.
#
# Default mode is one BOUNDED attempt. A clean create uses that default and
# falls back to the ordinary flat layout on contention. An exact resume also
# defaults to the bounded attempt and hard-refuses on contention (it does not
# degrade flat). Passing mode `wait` makes this call WAIT for the lock instead
# (`fm_lock_acquire_wait`, the same unbounded-wait idiom this file already uses
# for its other fleet-shared locks). Only the recovery path under the explicit
# --herdr-resume-lock-wait opt-in passes `wait`, so unbounded blocking on a
# third-party session lock never becomes the default for every caller.
# Dead-owner reclaim inside `fm_lock_try_acquire` still bounds a wait against a
# holder that crashed mid-hold.
spawn_herdr_presentation_order_lock_acquire() {
  local session=${1:-} mode=${2:-} attempt lock_path
  HERDR_PRESENTATION_LOCK_BUSY=0
  [ -n "$session" ] || session=$(fm_backend_herdr_session)
  lock_path=$(fm_backend_herdr_presentation_session_lock_path "$session") || return 1
  HERDR_PRESENTATION_ORDER_LOCK="$lock_path"
  if [ "$mode" = wait ]; then
    fm_lock_acquire_wait "$HERDR_PRESENTATION_ORDER_LOCK"
    HERDR_PRESENTATION_ORDER_LOCK_HELD=1
    return 0
  fi
  attempt=0
  while [ "$attempt" -lt 50 ]; do
    if fm_lock_try_acquire "$HERDR_PRESENTATION_ORDER_LOCK"; then
      HERDR_PRESENTATION_ORDER_LOCK_HELD=1
      return 0
    fi
    attempt=$((attempt + 1))
    [ "$attempt" -ge 50 ] || sleep 0.1
  done
  if [ -n "${FM_LOCK_HELD_PID:-}" ] && fm_pid_alive "$FM_LOCK_HELD_PID"; then
    HERDR_PRESENTATION_LOCK_BUSY=1
  fi
  return 1
}

spawn_herdr_relaunch_uses_projection() {
  if [ "$SPAWN_CONTROL_PARENT" = 1 ] && [ -n "${FM_CONTROL_RELAUNCH_PRESENTATION:-}" ]; then
    # The control transaction committed to this placement before stopping
    # the old agent. Use the same decision even if configuration just changed.
    [ "$FM_CONTROL_RELAUNCH_PRESENTATION" != off ]
  else
    fm_backend_herdr_relaunch_uses_projection "$HERDR_SES" "$CONFIG" "$STATE" "$ID"
  fi
}

spawn_herdr_relaunch_presentation_lock() {
  local lock_path current
  if [ "$SPAWN_CONTROL_PARENT" != 1 ] || [ -z "${FM_CONTROL_RELAUNCH_PRESENTATION:-}" ]; then
    spawn_herdr_presentation_order_lock_acquire "$HERDR_SES"
    return $?
  fi
  lock_path=$(fm_backend_herdr_presentation_session_lock_path "$HERDR_SES") || return 1
  [ "$lock_path" = "$FM_CONTROL_RELAUNCH_PRESENTATION" ] || return 1
  fm_current_pid current || return 1
  # The immediate parent is waiting for this spawn and also owns the task's
  # control lock. Take over the reservation so normal spawn cleanup releases
  # it even on failure, at the same point as a directly acquired lock.
  fm_lock_handoff "$lock_path" "$PPID" "$current" || return 1
  HERDR_PRESENTATION_ORDER_LOCK=$lock_path
  HERDR_PRESENTATION_ORDER_LOCK_HELD=1
}

clear_relaunch_harness_wiring() {
  local harness=$1 wt=$2 state=$3 id=$4 kind=${5-} token_path token auth_path path
  # The wiring arms above match on harness PREFIXES, because a task launched
  # from a raw command records that command's basename rather than the exact
  # adapter name. The retirement tables are keyed by the exact adapter, so the
  # recorded value is resolved to its adapter first; otherwise a task recorded
  # as, say, `grok-2` would have wiring armed and never retired. An
  # unrecognized value resolves to no adapter, which is also the case in which
  # no wiring was armed to begin with.
  harness=$(fm_control_harness_family "$harness") || harness=
  token_path=$(fm_control_harness_turnend_token_path "$harness" "$state" "$id") || return 1
  token=
  if [ -n "$token_path" ] && [ -f "$token_path" ]; then
    IFS= read -r token <"$token_path" || [ -n "$token" ] || return 1
  fi
  auth_path=$(fm_control_harness_turnend_auth_path "$harness" "$token") || return 1
  if [ -n "$auth_path" ]; then
    rm -f -- "$auth_path" || return 1
  fi
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    rm -f -- "$path" || return 1
  done <<EOF
$(fm_control_harness_wiring_paths "$harness" "$wt" "$state" "$id" "$kind")
EOF
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    rm -rf -- "$path" || return 1
  done <<EOF
$(fm_control_harness_wiring_dirs "$harness" "$state" "$id")
EOF
}

spawn_herdr_presentation_order_lock_release() {
  [ "$HERDR_PRESENTATION_ORDER_LOCK_HELD" = 1 ] || return 0
  HERDR_PRESENTATION_ORDER_LOCK_HELD=0
  fm_lock_release "$HERDR_PRESENTATION_ORDER_LOCK" || true
}

# Batch dispatch (see header): when the first positional is an `id=repo` pair, treat every
# positional as one and spawn each by re-execing this script in single-task mode. We use
# the FM_ROOT path (not $0) so it works whatever cwd or relative path invoked us, and reuse
# the single path verbatim. A failed pair is reported and skipped; the rest still launch;
# exit is non-zero if any pair failed. Single-task invocations never carry an '=' in arg
# one (task ids are bare slugs), so they fall straight through to the logic below.
idpart=${POS[0]:-}
idpart=${idpart%%=*}
if [ "$RELAUNCH" -eq 1 ] && [ "${#POS[@]}" -gt 0 ] && [ "${POS[0]}" != "$idpart" ]; then
  echo "error: --relaunch is single-task only; relaunch each task explicitly" >&2
  exit 1
fi
if [ "${#POS[@]}" -gt 0 ] && [ "${POS[0]}" != "$idpart" ] && case "$idpart" in */*) false ;; *) true ;; esac then
  [ "$DURING_PAUSE" = 0 ] || { echo 'error: --during-pause requires one exact worker' >&2; exit 2; }
  [ "$INSTALLATION" != 1 ] || { echo 'error: --installation does not support project batches' >&2; exit 2; }
  if [ "$KIND" != secondmate ] && [ -z "$HARNESS_ARG" ] && [ -f "$CONFIG/crew-dispatch.json" ]; then
    echo "error: config/crew-dispatch.json is active - pass an explicit harness resolved from the dispatch rules (the consultation backstop, so the rules are never silently skipped)." >&2
    exit 1
  fi
  rc=0
  shared_args=()
  [ -z "$HARNESS_ARG" ] || shared_args+=(--harness "$HARNESS_ARG")
  [ -z "$MODEL" ] || shared_args+=(--model "$MODEL")
  [ -z "$EFFORT" ] || shared_args+=(--effort "$EFFORT")
  [ -z "$BACKEND_ARG" ] || shared_args+=(--backend "$BACKEND_ARG")
  # One delivery contract applies to every pair in a batch, exactly like the shared
  # harness. Each pair still re-validates it against its own brief, so a batch
  # spanning several modes is two invocations rather than a silent mixed dispatch.
  [ "$MODE_SET" -eq 0 ] || shared_args+=(--mode "$MODE")
  [ "$YOLO_SET" -eq 0 ] || shared_args+=(--yolo "$YOLO")
  [ "$BRANCH_PREFIX_SET" -eq 0 ] || shared_args+=(--branch-prefix "$BRANCH_PREFIX")
  [ "$BASE_BRANCH_SET" -eq 0 ] || shared_args+=(--base-branch "$BASE_BRANCH")
  [ "$HERDR_RESUME_LOCK_WAIT" -eq 0 ] || shared_args+=(--herdr-resume-lock-wait)
  for pair in "${POS[@]}"; do
    case "$pair" in
    *=*) : ;;
    *)
      echo "error: batch dispatch expects every argument as id=repo; got '$pair'" >&2
      rc=2
      continue
      ;;
    esac
    if [ "$KIND" = secondmate ]; then
      echo "error: batch dispatch does not support --secondmate; spawn each secondmate explicitly" >&2
      rc=2
      continue
    fi
    pair_args=("${pair%%=*}" "${pair#*=}" "${shared_args[@]+"${shared_args[@]}"}")
    [ "$KIND" != scout ] || pair_args+=(--scout)
    pair_rc=0
    FM_SPAWN_NO_GUARD=1 "$FM_ROOT/bin/fm-spawn.sh" "${pair_args[@]}" || pair_rc=$?
    if [ "$pair_rc" -eq "$FM_PROJECT_CAPACITY_DEFER_EXIT" ]; then
      echo "batch: DEFERRED ${pair%%=*} (${pair#*=}) - capacity does not admit it, so it stays queued" >&2
      [ "$rc" -ne 0 ] || rc=$FM_PROJECT_CAPACITY_DEFER_EXIT
    elif [ "$pair_rc" -ne 0 ]; then
      echo "batch: FAILED to spawn ${pair%%=*} (${pair#*=})" >&2
      # The failed child has already queued its task-specific verdict.
      SPAWN_NOTICE_ID=''
      rc=1
    fi
  done
  exit "$rc"
fi
ID=${POS[0]:-}
# shellcheck source=bin/fm-diag.sh
if . "$SCRIPT_DIR/fm-diag.sh" 2>/dev/null; then
  fm_diag_flow_begin spawn "$ID" validate 2>/dev/null || :
fi
# A saved dispatch can outlive the matrix it was selected from. When its
# category no longer lists the saved profile in the effective matrix of the
# brief's pilot arm, the automatic dispatcher's
# selector picks the current one. The saved arguments stay as ordered, so every
# later replay selects again. When the selector cannot decide, the saved
# profile reaches the category check below and is refused there.
if [ "${FM_AUTODISPATCH:-0}" = 1 ] && [ "${FM_SPAWN_DEFERRED_RETRY:-0}" = 1 ] && [ "${FM_MODEL_CATEGORY_OVERRIDE:-0}" != 1 ] &&
  [ -n "$HARNESS_ARG" ] && [ -f "$CONFIG/crew-dispatch.json" ] && [ -f "$DATA/$ID/brief.md" ] &&
  ! fm_dispatch_profile_listed <(fm_dispatch_matrix "$CONFIG" "$(fm_brief_dispatch_arm "$DATA/$ID/brief.md")") "$(sed -n 's/^Dispatch category: //p' "$DATA/$ID/brief.md" | head -n 1)" \
    "$HARNESS_ARG" "$MODEL" "$EFFORT"; then
  if replay_profile=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    bash "$SCRIPT_DIR/fm-autodispatch.sh" --profile "$ID" "$EFFORT"); then
    replay_saved="$HARNESS_ARG ${MODEL:-default} ${EFFORT:-default}"
    { IFS= read -r HARNESS_ARG; IFS= read -r MODEL; IFS= read -r EFFORT; } <<< "$replay_profile"
    MODEL_SET=1 EFFORT_SET=1
    echo "note: re-resolved the saved dispatch of $ID: config/crew-dispatch.json no longer lists $replay_saved; launching with $HARNESS_ARG $MODEL $EFFORT" >&2
  fi
fi
fm_task_id_creation_valid "$ID" || {
  echo "error: invalid task id" >&2
  exit 2
}
if [ "$RELAUNCH" -eq 0 ] && [ "$KIND" = ship ]; then
  BRANCH="$BRANCH_PREFIX$ID"
  if ! git check-ref-format --branch "$BRANCH" >/dev/null 2>&1; then
    echo "error: --branch-prefix and task id must form a valid git branch (got '$BRANCH')" >&2
    exit 1
  fi
fi
if [ -e "$STATE" ] || [ -L "$STATE" ]; then
  fm_backlog_directory_present "$STATE" "state directory" || {
    echo "error: spawn refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
    exit 1
  }
elif [ "$RELAUNCH" -eq 1 ]; then
  echo "error: spawn refused: state directory does not exist at $STATE" >&2
  exit 1
fi
# shellcheck source=bin/fm-autodispatch-pause-lib.sh
. "$SCRIPT_DIR/fm-autodispatch-pause-lib.sh"
if [ "$DURING_PAUSE" = 1 ]; then
  fm_general_pause_order_allowed || exit $?
  order_pause_epoch=$(fm_general_pause_epoch "$STATE")
  pause_kind=$KIND
  [ "$RELAUNCH" != 1 ] || pause_kind=$(fm_meta_get "$STATE/$ID.meta" kind)
  [ "$pause_kind" != secondmate ] || { echo 'error: --during-pause requires a worker' >&2; exit 2; }
elif [ "$RELAUNCH" = 1 ] || [ "$KIND" = host ]; then
  pause_kind=$KIND
  [ "$RELAUNCH" != 1 ] || pause_kind=$(fm_meta_get "$STATE/$ID.meta" kind)
  [ "$pause_kind" = secondmate ] || fm_general_pause_admit "$STATE" "$ID" || exit $?
fi
# Role partition: spawning NEW work is MAIN-owned while attended. A relaunch of
# an existing task is legitimate branch recovery (fm-control drives it through
# this same entrypoint), so only a fresh spawn refuses the branch actor
# (contract: bin/fm-lease-lib.sh; no-op in homes without a branch actor). While
# the away-posture record exists main is parked and a fresh spawn of queued
# work relocates to the branch, under the record's spend cap below - the same
# cap main meets in that posture. Queued means a dispatchable backlog item:
# one already queued at entry, or one the branch filed itself because the
# captain's away words explicitly call for that work (its backlog note cites
# the words); filing the item the captain asked for is not inventing work.
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
if [ "$RELAUNCH" -ne 1 ]; then
  fm_lease_forbid_branch "new-task spawn (fm-spawn)" --away-relocated
fi
spawn_refuse_if_away_spend_cap() {
  local cap live
  [ "$RELAUNCH" -ne 1 ] || return 0
  [ "$KIND" != secondmate ] || return 0
  [ -f "$STATE/.afk-contract" ] || return 0
  FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-afk-contract.sh" validate >/dev/null 2>&1 || return 0
  [ "$(FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-afk-contract.sh" mode 2>/dev/null)" = away ] || return 0
  cap=$(FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-afk-contract.sh" field spend_max_concurrent_workers 2>/dev/null || true)
  case "$cap" in
  '' | *[!0-9]* | 0) return 0 ;;
  esac
  live=$(FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-afk-contract.sh" live-workers 2>/dev/null || true)
  case "$live" in
  '' | *[!0-9]*)
    echo "error: spawn refused - the away-posture record caps concurrent workers at $cap and this home's live ordinary task count could not be read; task $ID stays queued (spend cap: bin/fm-afk-contract.sh)" >&2
    exit 1
    ;;
  esac
  if [ "$live" -ge "$cap" ]; then
    echo "error: spawn refused - the away-posture record caps concurrent workers at $cap and $live ordinary task(s) are live in this home; task $ID stays queued for the captain's return or for a worker to finish (spend cap: bin/fm-afk-contract.sh)" >&2
    exit 1
  fi
}
# Spend cap (bin/fm-afk-contract.sh's spend_max_concurrent_workers): while an
# away record exists (never a quiet-mode one, whose captain is present and
# spends as attended: bin/fm-afk-contract.sh mode), a fresh ordinary spawn
# refuses for BOTH actors once this home already holds that many ordinary task
# records, counted by that script's own `live-workers`, which is also the count
# its entry records as the cap. A relaunch replaces a worker that already
# counts, and a secondmate is a persistent home rather than spend, so both are
# exempt. Checked before any endpoint, worktree, or record
# exists, so a refusal costs nothing to unwind; rechecked after the task-set
# lock so two fresh spawns cannot both publish from a stale count.
spawn_refuse_if_away_spend_cap
spawn_require_relocated_queued_work() {
  local actor
  [ "$RELAUNCH" -ne 1 ] || return 0
  actor=$(fm_lease_actor) || exit "$FM_LEASE_REFUSE_EXIT"
  [ "$actor" = branch ] || return 0
  if [ "$KIND" = secondmate ]; then
    fm_lease_forbid_branch "new-task spawn (fm-spawn)"
  fi
  fm_lease_forbid_branch "new-task spawn (fm-spawn)" --away-relocated
  if ! fm_backlog_row_probe "$DATA" "$ID" || [ "$FM_BACKLOG_ROW_STATE" != "queued no no" ]; then
    echo "error: spawn refused - the supervision branch under the away-posture record may dispatch only queued unblocked work (already queued, or filed by the branch from the captain's away words); task $ID has no dispatchable backlog item in this home" >&2
    exit 1
  fi
}
resolve_project_dir_arg() {
  local path=$1
  case "$path" in
  projects/*) printf '%s/%s\n' "$PROJECTS" "${path#projects/}" ;;
  *) printf '%s\n' "$path" ;;
  esac
}

# The stable replay reason is shared by all retries. Keep changing process
# details on the direct caller's diagnostic stream only.
spawn_task_set_notice() {  # <lock directory> <recorded role> <recorded pid>
  local lock=$1 role=$2 holder=$3 current stamp now age=unknown
  case "$role" in task-spawn|forced-teardown) ;; *) role=unknown ;; esac
  [[ $holder =~ ^[1-9][0-9]{0,9}$ ]] && [ -f "$lock/pid" ] && [ ! -L "$lock/pid" ] || return 0
  if stamp=$(fm_path_mtime "$lock/pid") && [[ $stamp =~ ^[0-9]+$ ]]; then
    fm_epoch_seconds_to now
    if [ "$now" -ge "$stamp" ]; then age="$((now - stamp))s"; fi
  fi
  fm_lock_read_value current "$lock/pid"
  [ "$current" = "$holder" ] && fm_lock_birth_matches "$lock" "$holder" || return 0
  printf 'task %s: home task-set lock held (role=%s, recorded PID=%s, age=%s)\n' "$ID" "$role" "$holder" "$age" >&2
}

# The watcher owns ordered replay and performs the full admission again.
# Save only work it can replay, without creating launch resources or replacing
# an already saved dispatch for the same task.
spawn_save_task_set_wait() {
  local project project_arg reason_file="$STATE/$ID.spawn-deferred.reason"
  case "$KIND" in ship|scout) ;; *) return 1 ;; esac
  [ "$DURING_PAUSE" = 0 ] && [ -f "$DATA/$ID/brief.md" ] &&
    fm_backlog_row_probe "$DATA" "$ID" && [ "$FM_BACKLOG_ROW_STATE" = "queued no no" ] || return 1
  if [ "$INSTALLATION" = 1 ]; then
    fm_installation_scout_brief_valid "$DATA/$ID" || return 1
    project="$DATA/$ID/work"
  else
    project_arg=${POS[1]:-}
    [ -n "$project_arg" ] || return 1
    project=$(CDPATH='' cd -- "$(resolve_project_dir_arg "$project_arg")" && pwd) || return 1
    case "$project_arg" in
      /* | projects/*) ;;
      *) SPAWN_ARGS[PROJECT_ARG_INDEX]=$project ;;
    esac
  fi
  # Take only the per-task lock, without waiting or trying to retake the
  # home lock. This serializes publication with another launch of this ID.
  SPAWN_TASK_LOCK="$STATE/.spawn-$ID.lock"
  fm_lock_try_acquire "$SPAWN_TASK_LOCK" || return 1
  SPAWN_TASK_LOCK_HELD=1
  [ ! -e "$STATE/$ID.meta" ] && [ ! -L "$STATE/$ID.meta" ] || return 1
  fm_dispatch_wait_save_request "$ID" "$project" "${SPAWN_ARGS[@]}" || return 1
  if [ ! -e "$reason_file" ] && [ ! -L "$reason_file" ]; then
    (set -C; printf '%s\n' "$FM_DISPATCH_TASK_SET_WAIT" > "$reason_file") ||
      echo "warning: could not record contention reason for $ID" >&2
  fi
}

if [ "$RELAUNCH" -eq 1 ]; then
  SPAWN_CONTROL_LOCK="$STATE/.control-$ID.lock"
  control_owner=$(cat "$SPAWN_CONTROL_LOCK/pid" 2>/dev/null || true)
  if [ "$control_owner" = "$PPID" ] && fm_pid_alive "$control_owner"; then
    SPAWN_CONTROL_PARENT=1
  elif [ "$(fm_lease_actor)" = branch ]; then
    # Role partition refinement: branch recovery relaunches only through the
    # fm-control transaction that owns the control lock, never by invoking
    # this entrypoint directly (contract: bin/fm-lease-lib.sh).
    echo "error: relaunch (fm-spawn) refused - the supervision branch must relaunch through fm-control" >&2
    exit "$FM_LEASE_REFUSE_EXIT"
  elif fm_lock_try_acquire "$SPAWN_CONTROL_LOCK"; then
    SPAWN_CONTROL_LOCK_HELD=1
  else
    echo "error: another lifecycle action is already running for task $ID" >&2
    exit 1
  fi
fi
quota_resume=0
if [ "$RELAUNCH" -eq 1 ] && [ "$(fm_meta_get "$STATE/$ID.parked" park_cause)" = codex-weekly-quota ]; then
  if [ "${FM_CONTROL_QUOTA_RESUME:-0}" != 1 ] || [ -z "${FM_CONTROL_RELAUNCH_TX:-}" ]; then
    echo "deferred: use fm-control.sh $ID resume to continue from the Codex weekly quota checkpoint" >&2
    exit 75
  fi
  quota_resume=1
fi
if [ "$RELAUNCH" -eq 0 ] || [ "$quota_resume" = 1 ]; then
  # A launch takes its request from arguments and files. A command helper
  # waiting on an inherited pipe could otherwise pin the entire task set.
  if [ ! -t 0 ]; then exec </dev/null; fi
  mkdir -p "$STATE" || {
    echo "error: could not create parent state directory" >&2
    exit 1
  }
  fm_backlog_directory_present "$STATE" "state directory" || {
    echo "error: spawn refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
    exit 1
  }
  # A FRESH spawn changes which tasks this home has, so it must not interleave
  # with a forced teardown that has already enumerated that set: a record
  # published inside the enumerate-then-remove window is invisible to the
  # teardown's per-task preflight but visible to its cleanup, and gets mutated
  # while never lifecycle-locked (bin/fm-wake-lib.sh's fm_task_set_lock_path
  # owns the evidence; bin/fm-teardown.sh holds the same lock from enumeration
  # through cleanup). Taken before this task's own locks, matching the
  # acquisition order documented there, and held through publication.
  #
  # An ordinary relaunch keeps its lane. A quota-parked resume needs the
  # same capacity reservation as a fresh launch.
  #
  # A home being removed cannot safely accept a launch or a retry.
  # Only known spawn contention permits a fresh explicit deferral.
  fm_diag_flow_step task-lock 2>/dev/null || :
  SPAWN_TASK_SET_LOCK=$(fm_task_set_lock_path "$STATE") || {
    echo "error: could not resolve the task-set lock for $STATE" >&2
    exit 1
  }
  lock_role_deadline=$((SECONDS + 5))
  while ! fm_lock_try_acquire "$SPAWN_TASK_SET_LOCK"; do
    lock_role=$(fm_lock_role "$SPAWN_TASK_SET_LOCK" 2>/dev/null || true)
    # The owner publishes its role after acquiring the lock. Recheck during
    # that interval, also covering a holder that released before the read.
    if [ -z "$lock_role" ] && [ "$SECONDS" -lt "$lock_role_deadline" ]; then
      sleep 0.1
      continue
    fi
    if [ "${FM_AUTODISPATCH:-0}" = 1 ] && { [ "${FM_SPAWN_DEFERRED_RETRY:-0}" = 1 ] || [ "$lock_role" = task-spawn ] ||
      { [ -z "$lock_role" ] && [ -n "${FM_LOCK_HELD_PID:-}" ] && [ ! -e "$SPAWN_TASK_SET_LOCK" ] && [ ! -L "$SPAWN_TASK_SET_LOCK" ]; }; }; then
      printf '%s\n' "$SPAWN_TASK_SET_LOCK" > "$STATE/.autodispatch-lock-$ID" || exit 1
      if [ "${FM_SPAWN_DEFERRED_RETRY:-0}" = 1 ]; then
        echo "deferred: another process holds this home's task-set lock" >&2
      fi
      exit 76
    fi
    if [ "${FM_AUTODISPATCH:-0}" != 1 ]; then
      spawn_task_set_notice "$SPAWN_TASK_SET_LOCK" "$lock_role" "${FM_LOCK_HELD_PID:-}"
    fi
    case "$lock_role" in
      task-spawn)
        if spawn_save_task_set_wait; then
          echo "deferred: $FM_DISPATCH_TASK_SET_WAIT; saved the dispatch of $ID for the watcher" >&2
          exit "$FM_PROJECT_CAPACITY_DEFER_EXIT"
        fi
        echo "error: this home's task set is locked by another spawn; no new dispatch was saved for $ID" >&2
        ;;
      forced-teardown)
        echo "error: this home's task set is locked by a forced teardown; refusing to create task $ID rather than racing it" >&2
        ;;
      *)
        echo "error: this home's task set is locked by another operation; refusing to create task $ID rather than racing it" >&2
        ;;
    esac
    exit 1
  done
  if ! fm_lock_set_role "$SPAWN_TASK_SET_LOCK" task-spawn; then
    fm_lock_release "$SPAWN_TASK_SET_LOCK" || true
    echo "error: could not record task-set lock holder for spawn of $ID" >&2
    exit 1
  fi
  SPAWN_TASK_SET_LOCK_HELD=1
  fm_diag_flow_step preflight 2>/dev/null || :
  if [ "$RELAUNCH" -eq 0 ]; then
    spawn_refuse_if_away_spend_cap
    spawn_require_relocated_queued_work
  fi
fi
if [ "$KIND" = secondmate ]; then
  if spawn_remote_secondmate "$ID"; then
    exit 0
  else
    remote_spawn_rc=$?
  fi
  [ "$remote_spawn_rc" -eq 3 ] || exit "$remote_spawn_rc"
fi
# Backend selection (data/fm-backend-design-d7): explicit --backend, else
# FM_BACKEND env, else config/backend, else runtime auto-detection, else
# default tmux (fm_backend_name). fm_backend_validate_spawn refuses unknown or
# non-spawn-capable backends. The resolved value is
# recorded in meta only when it is NOT tmux (fm-teardown.sh and fm-watch.sh's
# window_backend/fm_backend_of_meta already treat an absent backend= as tmux),
# so the default path's meta stays byte-identical.
if [ "$RELAUNCH" -eq 0 ]; then
  if [ "$BACKEND_SET" -eq 1 ]; then
    BACKEND=$BACKEND_ARG
  else
    BACKEND=$(fm_backend_name)
  fi
  fm_backend_validate_spawn "$BACKEND" || exit 1
  fm_backend_source "$BACKEND" || exit 1

fi
SPAWN_TASK_LOCK="$STATE/.spawn-$ID.lock"
if ! fm_lock_try_acquire "$SPAWN_TASK_LOCK"; then
  echo "error: another spawn is already creating task $ID" >&2
  exit 1
fi
SPAWN_TASK_LOCK_HELD=1
# An automatic allocation waiter may already have derived a new invocation
# when an explicit launch saves its order. Leave that order to the replay,
# which rechecks the exact arguments under these same locks.
if [ "$RELAUNCH" -eq 0 ] && [ "${FM_AUTODISPATCH:-0}" = 1 ] && [ "${FM_SPAWN_DEFERRED_RETRY:-0}" != 1 ] &&
  fm_dispatch_wait_has_request "$STATE/$ID.spawn-deferred"; then
  echo "deferred: the saved dispatch of $ID is waiting for the watcher" >&2
  exit "$FM_PROJECT_CAPACITY_DEFER_EXIT"
fi
PROJ=
ARG3=
FIRSTMATE_HOME=
RAW_LAUNCH=0

# --relaunch adoption: every identity axis comes from the task's own validated
# durable record, never from the command line, so a relaunch can only ever
# re-launch the task it names. The endpoint identity check is the same shared
# validation teardown uses, so a malformed, ambiguous, or foreign record
# refuses here exactly as it refuses there.
RELAUNCH_PRIOR_HARNESS=
# 1 when the recorded endpoint is authoritatively gone and this relaunch must
# create a fresh one for the task rather than adopt its recorded address.
RELAUNCH_REBIND=0
RESUME_SCOPE_GEN=
if [ "$RELAUNCH" -eq 1 ]; then
  [ "${#POS[@]}" -eq 1 ] || {
    echo "error: --relaunch takes the task id only; its project or home comes from the task's own record" >&2
    exit 1
  }
  RELAUNCH_META="$STATE/$ID.meta"
  if [ ! -e "$RELAUNCH_META" ] && [ ! -L "$RELAUNCH_META" ]; then
    echo "error: --relaunch needs an existing task record; no $RELAUNCH_META" >&2
    exit 1
  fi
  fm_backlog_record_present "$RELAUNCH_META" "task record" "$STATE" || {
    echo "error: --relaunch refused: $FM_BACKLOG_TRANSITION_ERROR" >&2
    exit 1
  }
  SPAWN_META_LOCK=$(fm_meta_lock_path "$RELAUNCH_META") || exit 1
  fm_lock_acquire_wait "$SPAWN_META_LOCK"
  SPAWN_META_LOCK_HELD=1
  fm_backlog_record_present "$RELAUNCH_META" "task record" "$STATE" || {
    echo "error: --relaunch refused after locking: $FM_BACKLOG_TRANSITION_ERROR" >&2
    exit 1
  }
  if [ "$SPAWN_CONTROL_PARENT" = 1 ] && [ "${FM_CONTROL_RELAUNCH_VERB:-}" = resume ] &&
     fm_task_parking_confirmed "$STATE/$ID.parked"; then
    fm_meta_get "$RELAUNCH_META" spawn_gen prior_spawn_gen
    if [ -n "$prior_spawn_gen" ] && [ "$(fm_meta_get "$STATE/$ID.parked" spawn_gen)" = "$prior_spawn_gen" ]; then
      # Carry scope authority only across a resume of the recorded launch.
      fm_meta_get "$RELAUNCH_META" scope_authority_gen RESUME_SCOPE_GEN
      RESUME_SCOPE_GEN=${RESUME_SCOPE_GEN:-$prior_spawn_gen}
    fi
  fi
  fm_backend_validate_task_endpoint "$RELAUNCH_META" "$ID" || exit 1
  BACKEND=$FM_BACKEND_VALIDATED_BACKEND
  RELAUNCH_TARGET=$FM_BACKEND_VALIDATED_TARGET
  fm_backend_validate_spawn "$BACKEND" || exit 1
  fm_backend_source "$BACKEND" || exit 1
  # A relaunch must PROVE the previous agent is gone before it launches another
  # one into the same endpoint, and only tmux and herdr have a recovery-grade
  # classifier that can (bin/fm-control-lib.sh owns that capability table).
  fm_control_backend_state_verified "$BACKEND" || {
    echo "error: backend '$BACKEND' has no recovery-grade agent-state classifier, so a relaunch cannot prove the previous agent exited; refusing rather than risking two agents in one endpoint" >&2
    exit 1
  }
  # Two states are agent-free, and both license a relaunch:
  #   dead    - the endpoint exists and confidently holds no agent. The
  #             endpoint is ADOPTED, so the task keeps its exact address.
  #   missing - the endpoint itself is gone. There is no endpoint AND therefore
  #             no agent, so a relaunch cannot adopt it: it CREATES a fresh
  #             endpoint in the recorded worktree and the published record
  #             rebinds to it.
  # `missing` is NOT one state, and that is what the duplicate-agent argument
  # turns on. fm_backend_agent_state's per-backend `missing` conflates "the
  # endpoint was DESTROYED" with "the endpoint is UNREACHABLE from here right
  # now", and an unreachable endpoint can still hold the live agent this
  # relaunch would duplicate. So absence is PROVEN before it may rebind, never
  # inferred from a failed read - and only HERDR can prove it:
  #   herdr - the recorded session's server is started, and the recorded pane is
  #           RE-READ through that session's own socket. `dead` means the pane
  #           survived the restart and is adopted after all; `alive` means the
  #           agent came back and refuses; only a second `missing` proves the
  #           pane itself did not survive.
  #   tmux  - REFUSES, always. A task record carries no socket identity for its
  #           endpoint, and a server-wide inventory describes only the server
  #           this process addresses, so no read available here can tell "gone"
  #           from "on a server I cannot see". A tmux `missing` therefore stays
  #           as deadlocked as it was before this change - deliberately, and
  #           with the reason stated rather than guessed past.
  # Every transient or self-contradicting read stays `unreadable`/`ambiguous`
  # and refuses as it always did (bin/fm-backend.sh's fm_backend_agent_state
  # owns that vocabulary). The proof itself lives in one place for the whole
  # control plane - fm_control_endpoint_absence_verdict - so `exit` and
  # `relaunch` cannot reach two different answers about one endpoint.
  RELAUNCH_STATE=$(fm_backend_agent_state "$BACKEND" "$RELAUNCH_TARGET")
  if fm_control_absence_recheck_applies "$BACKEND" "$RELAUNCH_STATE"; then
    RELAUNCH_ABSENCE=$(fm_control_endpoint_absence_verdict "$BACKEND" "$RELAUNCH_TARGET" "$RELAUNCH_META")
    case "${RELAUNCH_ABSENCE%%$'\t'*}" in
      gone) RELAUNCH_STATE=missing ;;
      dead) RELAUNCH_STATE=dead ;;
      alive) RELAUNCH_STATE=alive ;;
      *)
        echo "error: task $ID's recorded endpoint $RELAUNCH_TARGET reads '$RELAUNCH_STATE', but ${RELAUNCH_ABSENCE#*$'\t'}. An endpoint that cannot be proven absent may still hold a live agent on this task's worktree; refusing rather than launching a second agent into it" >&2
        exit 1
        ;;
    esac
  fi
  case "$RELAUNCH_STATE" in
    dead) ;;
    missing) RELAUNCH_REBIND=1 ;;
    *)
      echo "error: task $ID's endpoint reads '$RELAUNCH_STATE'; a relaunch requires a positively agent-free endpoint (stop the agent first with bin/fm-control.sh $ID exit)" >&2
      exit 1
      ;;
  esac
  RELAUNCH_PRIOR_HARNESS=$(fm_meta_get "$RELAUNCH_META" harness)
  KIND=$(fm_meta_get "$RELAUNCH_META" kind)
  [ -n "$KIND" ] || KIND=ship
  INSTALLATION=$(fm_meta_get "$RELAUNCH_META" installation_audit)
  [ "$INSTALLATION" = 1 ] || INSTALLATION=0
  # A secondmate whose endpoint is gone already has ONE owner for that
  # recovery: the session-start liveness sweep respawns it with
  # `fm-spawn.sh <id> --secondmate`, which stands its home's own workspace back
  # up (bin/fm-bootstrap.sh; the secondmate-provisioning skill). Rebinding one
  # here as well would be a second path to the same outcome, so this refuses
  # and names the one that owns it.
  if [ "$RELAUNCH_REBIND" -eq 1 ] && [ "$KIND" = secondmate ]; then
    echo "error: secondmate $ID's recorded endpoint is gone; its recovery is owned by the secondmate respawn path, not by relaunch (run bin/fm-spawn.sh $ID --secondmate, or let the session-start liveness sweep do it)" >&2
    exit 1
  fi
  MODE=$(fm_meta_get "$RELAUNCH_META" mode)
  YOLO=$(fm_meta_get "$RELAUNCH_META" yolo)
  UPSTREAM_CONSENT=$(fm_meta_get "$RELAUNCH_META" upstream_consent)
  if [ "$KIND" = ship ]; then
    BRANCH=$(fm_meta_get "$RELAUNCH_META" branch)
    [ -n "$BRANCH" ] || BRANCH="fm/$ID"
    if ! git check-ref-format --branch "$BRANCH" >/dev/null 2>&1; then
      echo "error: task $ID has an invalid recorded ship branch '$BRANCH'" >&2
      exit 1
    fi
  fi
  RELAUNCH_WT=$(fm_meta_get "$RELAUNCH_META" worktree)
  [ -n "$RELAUNCH_WT" ] && [ -d "$RELAUNCH_WT" ] || {
    echo "error: task $ID's recorded worktree '${RELAUNCH_WT:-none}' is missing; refusing to relaunch without the local copy its work lives in" >&2
    exit 1
  }
  if [ "$KIND" = secondmate ]; then
    FIRSTMATE_HOME=$(fm_meta_get "$RELAUNCH_META" home)
    [ -n "$FIRSTMATE_HOME" ] || FIRSTMATE_HOME=$RELAUNCH_WT
  else
    PROJ=$(fm_meta_get "$RELAUNCH_META" project)
    [ -n "$PROJ" ] || [ "$INSTALLATION" = 1 ] || {
      echo "error: task $ID has no recorded project; refusing to relaunch" >&2
      exit 1
    }
  fi
  if [ "$BACKEND" = herdr ]; then
    # fm-spawn uses HERDR_PANE_ID for the TASK's pane, while the herdr adapter
    # reads that SAME name as the pane THIS process is itself running in
    # (fm_backend_herdr_launcher_identity). The record is about to overwrite it,
    # so keep what herdr actually injected: a rebind still has to prove its own
    # launcher identity, and a task's recorded pane is not it.
    RELAUNCH_LAUNCHER_PANE_ID=${HERDR_PANE_ID:-}
    HERDR_SES=$(fm_meta_get "$RELAUNCH_META" herdr_session)
    HERDR_WORKSPACE_ID=$(fm_meta_get "$RELAUNCH_META" herdr_workspace_id)
    HERDR_TAB_ID=$(fm_meta_get "$RELAUNCH_META" herdr_tab_id)
    HERDR_PANE_ID=$(fm_meta_get "$RELAUNCH_META" herdr_pane_id)
  fi
  # With no explicit harness, a relaunch reuses the harness already recorded
  # for this task. It must NOT fall through to the fresh-spawn config
  # resolution, which would silently move an existing task onto whatever the
  # crew or secondmate default currently says. Choosing a different harness is
  # the caller's explicit decision, made with --harness (bin/fm-control.sh
  # resolves that decision, including a secondmate's durable pin).
  ARG3=${HARNESS_ARG:-$RELAUNCH_PRIOR_HARNESS}
  [ -n "$ARG3" ] || {
    echo "error: task $ID has no recorded harness; pass --harness to relaunch it" >&2
    exit 1
  }
elif [ "$INSTALLATION" = 1 ]; then
  ARG3=$HARNESS_ARG
elif [ "$KIND" = host ]; then
  [ "${#POS[@]}" -eq 1 ] || { echo 'error: --host takes no project; use --harness' >&2; exit 2; }
  [ "$BASE_BRANCH_SET" -eq 0 ] || { echo 'error: --host has no base branch' >&2; exit 2; }
  ARG3=$HARNESS_ARG
elif [ "$KIND" = secondmate ]; then
  case "${POS[1]:-}" in
  '' | claude | codex  )
    ARG3=${POS[1]:-}
    ;;
  *' '*)
    if [ "${#POS[@]}" -gt 2 ] || [ -d "${POS[1]}" ]; then
      FIRSTMATE_HOME=${POS[1]}
      ARG3=${POS[2]:-}
    else
      ARG3=${POS[1]}
    fi
    ;;
  *)
    FIRSTMATE_HOME=${POS[1]}
    ARG3=${POS[2]:-}
    ;;
  esac
else
  PROJ=${POS[1]}
  ARG3=${POS[2]:-}
fi
[ -z "$HARNESS_ARG" ] || ARG3=$HARNESS_ARG

shell_quote() {
  printf "'"
  printf '%s' "$1" | sed "s/'/'\\\\''/g"
  printf "'"
}

# shellcheck source=bin/fm-spawn-template-lib.sh
. "$SCRIPT_DIR/fm-spawn-template-lib.sh"

case "$ARG3" in
*' '*) # raw launch command (unverified-adapter escape hatch)
  RAW_LAUNCH=1
  LAUNCH=$ARG3
  HARNESS=""
  for word in $LAUNCH; do
    case "$word" in [A-Za-z_]*=*) continue ;; *)
      HARNESS=$(basename "$word")
      break
      ;;
    esac
  done
  ;;
'')
  # No explicit harness: resolve from config. A secondmate AGENT launches on the
  # secondmate harness (config/secondmate-harness -> config/crew-harness -> own);
  # every other kind uses the crew harness only when no dispatch profile file is
  # active. Resolving here on every spawn is what makes the split DURABLE - a
  # respawn (recovery, /updatefirstmate, restart) re-resolves, so
  # config/secondmate-harness keeps governing secondmate launches across restarts.
  # The launch_template lookup below is the unverified-adapter guard for both
  # kinds: a harness with no template aborts the spawn.
  if [ "$KIND" = secondmate ]; then
    HARNESS=$("$FM_ROOT/bin/fm-harness.sh" secondmate "$ID")
    harness_src='config/secondmate-harness (falling back to config/crew-harness)'
  else
    if [ -f "$CONFIG/crew-dispatch.json" ]; then
      echo "error: config/crew-dispatch.json is active - pass an explicit harness resolved from the dispatch rules (the consultation backstop, so the rules are never silently skipped)." >&2
      exit 1
    fi
    HARNESS=$("$FM_ROOT/bin/fm-harness.sh" crew)
    harness_src='config/crew-harness'
  fi
  LAUNCH=$(launch_template "$HARNESS" "$KIND") || {
    echo "error: no launch template for harness '$HARNESS' (from $harness_src or detection); pass a raw launch command to use an unverified adapter" >&2
    exit 1
  }
  ;;
*)
  HARNESS=$ARG3
  LAUNCH=$(launch_template "$HARNESS" "$KIND") || {
    echo "error: unknown harness '$HARNESS'; pass a raw launch command to use an unverified adapter" >&2
    exit 1
  }
  ;;
esac

# A direct relaunch also has to respect a floor reached since control's
# preflight. No replacement metadata or agent has been published yet.
if [ "$RELAUNCH" -eq 1 ]; then
  fm_quota_admit_replacement "$STATE" "$HARNESS" "$ID" || exit $?
fi

# config/crew-exclude-tools (header above): refuse before worker provisioning
# if this launch cannot honor the list. Secondmate agents are not covered.
if [ "$KIND" != secondmate ]; then
  fm_exclude_tools_check "$HARNESS" "$RAW_LAUNCH" "$CONFIG" >/dev/null || exit 1
fi


# config/secondmate-harness may carry optional model/effort tokens alongside the
# harness ("<harness> [<model>] [<effort>]"). They apply only when this is a
# --secondmate spawn and no explicit per-spawn harness/raw launch was supplied, so
# the harness itself came from the secondmate config fallback chain. Resolving
# here on every spawn makes the pin durable across respawns. Precedence: explicit
# --model/--effort flags still win over the file's tokens.
if [ "$KIND" = secondmate ] && [ -z "$ARG3" ]; then
  if [ "$MODEL_SET" -eq 0 ]; then
    SM_MODEL=$("$SCRIPT_DIR/fm-harness.sh" secondmate-model "$ID")
    [ -z "$SM_MODEL" ] || MODEL=$SM_MODEL
  fi
  if [ "$EFFORT_SET" -eq 0 ]; then
    SM_EFFORT=$("$SCRIPT_DIR/fm-harness.sh" secondmate-effort "$ID")
    if [ -n "$SM_EFFORT" ]; then
      case "$SM_EFFORT" in
      low | medium | high | xhigh | max | ultra) EFFORT=$SM_EFFORT ;;
      *) echo "warning: config/secondmate-harness effort token '$SM_EFFORT' is not one of low, medium, high, xhigh, max, ultra; ignoring" >&2 ;;
      esac
    fi
  fi
fi
# A relaunch on the recorded harness inherits only axes the caller omitted.
if [ "$RELAUNCH" -eq 1 ] && [ "$HARNESS" = "$RELAUNCH_PRIOR_HARNESS" ]; then
  [ "$MODEL_SET" -eq 1 ] || MODEL=$(fm_meta_get "$RELAUNCH_META" model)
  [ "$EFFORT_SET" -eq 1 ] || EFFORT=$(fm_meta_get "$RELAUNCH_META" effort)
fi
DISPATCH_ARM='' DISPATCH_MATRIX=''
[ "$KIND" = secondmate ] || DISPATCH_ARM=$(fm_brief_dispatch_arm "$DATA/$ID/brief.md")
if [ "$RELAUNCH" -eq 0 ] && [ "$KIND" != secondmate ] && [ -r "$DATA/$ID/brief.md" ] && [ "${FM_MODEL_CATEGORY_OVERRIDE:-0}" != 1 ]; then
  brief_harness=$(sed -n 's/^Dispatch harness: //p' "$DATA/$ID/brief.md" 2>/dev/null || true)
  [ -z "$brief_harness" ] || [ "$brief_harness" = "$HARNESS" ] || { echo 'error: pass the harness selected in the brief' >&2; exit 1; }
  if [ -f "$CONFIG/crew-dispatch.json" ]; then
    brief_category=$(sed -n 's/^Dispatch category: //p' "$DATA/$ID/brief.md" 2>/dev/null || true)
    # The brief's pilot arm selects the effective matrix (bin/fm-pilot.py).
    DISPATCH_MATRIX=$(fm_dispatch_matrix "$CONFIG" "$DISPATCH_ARM") || {
      echo 'error: invalid dispatch matrix for this brief; fix config/crew-dispatch.json or skip with FM_MODEL_CATEGORY_OVERRIDE=1' >&2; exit 1
    }
    if [ -z "$MODEL" ]; then
      MODEL=$(printf '%s\n' "$DISPATCH_MATRIX" | jq -r --arg c "$brief_category" --arg h "$HARNESS" '
        (if $c == "default" and has("default") then [.default] else [.rules[]? | select(.category == $c) | .use] end)
        | map(if type == "array" then .[] else . end) | map(select(.harness == $h))
        | if length == 1 then (.[0].model // "") else "" end' 2>/dev/null) || MODEL=
    fi
  fi
  [ -n "$MODEL" ] || MODEL=$(sed -n 's/^Dispatch model: //p' "$DATA/$ID/brief.md" 2>/dev/null || true)
  if [ -z "$EFFORT" ] && [ -n "$DISPATCH_MATRIX" ]; then
    EFFORT=$(printf '%s\n' "$DISPATCH_MATRIX" | jq -r --arg c "$brief_category" --arg h "$HARNESS" --arg m "$MODEL" '
      (if $c == "default" and has("default") then [.default] else [.rules[]? | select(.category == $c) | .use] end)
      | map(if type == "array" then .[] else . end)
      | map(select(.harness == $h and ((.model // "") == "" or .model == $m)))
      | if length == 1 then (.[0].effort // "") else "" end' 2>/dev/null) || EFFORT=
  fi
  [ -n "$EFFORT" ] || EFFORT=$(sed -n 's/^Dispatch effort: //p' "$DATA/$ID/brief.md" 2>/dev/null || true)
fi
codex_launch_flags() {
  local values value
  values=$(python3 -I "$SCRIPT_DIR/fm-codex-launch-config.py" "$1" "$2" "$MODEL") || return 1
  while IFS= read -r value; do
    printf -- '-c %s ' "$(shell_quote "$value")"
  done <<< "$values"
}

CODEX_CONTEXT_FLAGS=
if [ "$KIND" != secondmate ] && [ "$HARNESS" = codex ] && [ "$RAW_LAUNCH" = 0 ]; then
  CODEX_CONTEXT_FLAGS=$(codex_launch_flags "$CONFIG" "$FM_ROOT") || exit 1
fi
# Validate the fully resolved profile before worktree or endpoint provisioning.
if [ "$EFFORT" = ultra ]; then
  "$SCRIPT_DIR/fm-harness.sh" validate-native-effort "$HARNESS" "$MODEL" "$EFFORT" || exit 1

fi
# Worker account pin (header above): resolved before any endpoint, worktree, or
# record exists. An absent pin selects nothing and leaves every later launch
# step exactly as it was. A pinned Claude root is exported here as well, so the
# trust registration below writes the store the worker will actually read.
RAW_COMMAND=
[ "$RAW_LAUNCH" = 0 ] || RAW_COMMAND=$ARG3
WORKER_ACCOUNT_MATE=
[ "$KIND" != secondmate ] || WORKER_ACCOUNT_MATE=$ID
WORKER_ACCOUNT=$(fm_worker_account_select "$HARNESS" "$CONFIG" "$MODEL" "$HARNESS" "$RAW_COMMAND" "$WORKER_ACCOUNT_MATE") || exit 1
WORKER_ACCOUNT_DECLARED=${WORKER_ACCOUNT%%$'\t'*}
WORKER_ACCOUNT_ROOT=${WORKER_ACCOUNT#*$'\t'}
WORKER_ACCOUNT_PROVIDER=${WORKER_ACCOUNT_ROOT#*$'\t'}
WORKER_ACCOUNT_ROOT=${WORKER_ACCOUNT_ROOT%%$'\t'*}
if [ -n "$WORKER_ACCOUNT" ] && [ "$HARNESS" = claude ]; then
  if [ -n "$WORKER_ACCOUNT_ROOT" ]; then
    export CLAUDE_CONFIG_DIR=$WORKER_ACCOUNT_ROOT
  else
    unset CLAUDE_CONFIG_DIR
  fi
fi

secondmate_registry_value() {
  secondmate_registry_field "$DATA/secondmates.md" "$1" "$2"
}

model_flag_for_harness() {
  local harness=$1 model=$2
  [ -n "$model" ] && [ "$model" != default ] || return 0
  case "$harness" in
  claude | codex  )
    printf -- '--model %s ' "$(shell_quote "$model")"
    ;;
  esac
}

effort_flag_for_harness() {
  local harness=$1 effort=$2 model=${3:-}
  [ -n "$effort" ] && [ "$effort" != default ] || return 0
  case "$harness" in
  claude)
    case "$effort" in
    low | medium | high | xhigh | max) printf -- '--effort %s ' "$(shell_quote "$effort")" ;;
    esac
    ;;
  codex)
    # The installed codex config schema uses model_reasoning_effort. The
    # installed model catalog supports max for gpt-5.6-luna; keep that level
    # scoped to the model whose catalog entry advertises it.
    case "$effort" in
    low | medium | high | xhigh) printf -- '-c %s ' "$(shell_quote "model_reasoning_effort=\"$effort\"")" ;;
    max)
      [ "$model" = gpt-5.6-luna ] || return 0
      printf -- '-c %s ' "$(shell_quote 'model_reasoning_effort="max"')"
      ;;
    esac
    ;;
  esac
}

json_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

# Claude Code path-checks the Read/Glob/Grep file tools (and an Edit's
# mandatory prior Read) against its working directories: the pane cwd plus
# every --add-dir. Since 2.1.257 the first outside read in --permission-mode
# auto parks the pane on a one-time interactive question instead of reading,
# and any "Block" answer on the machine lands
# permissions.blockReadsOutsideWorkingDirectories in user settings, which
# then refuses the same reads under --dangerously-skip-permissions too. A
# Firstmate worker always reads outside its cwd - a secondmate's steers live
# in the PARENT home's state/<id>.inbox, and a ship or scout worker's launch
# record, steers, and brief live in this home's state/operational-inbox,
# state/<id>.inbox, and data/<id>, plus the code root's .agents/skills so the
# worker can read the skill file the launch role names as the fallback for a
# session where the skill name does not resolve - so every Claude launch,
# fresh spawn and relaunch, in both permission modes, grants exactly those
# task-channel directories. The skills grant is that directory, not the
# checkout root, so the grant does not open the whole checkout. Paths resolve
# as real paths
# (real paths under the task's home). The state channel dirs are created
# lazily by their first record, so they are made here: an --add-dir naming a
# directory that does not exist at launch would leave the channel created
# later outside the grant. The grant never covers the whole state/ (watcher
# internals live there) or anything wider.
claude_add_dirs_flag() {  # <kind> <state-dir> <data-dir> <code-root> <task-id>
  local kind=$1 state_dir=$2 data_dir=$3 code_root=$4 id=$5
  local state_real data_real root_real out='' d
  local dirs=()
  state_real=$(cd "$state_dir" && pwd -P) || return 1
  case "$kind" in
  secondmate)
    mkdir -p "$state_real/$id.inbox/handled" || return 1
    dirs=("$state_real/$id.inbox")
    ;;
  *)
    data_real=$(cd "$data_dir" && pwd -P) || return 1
    root_real=$(cd "$code_root" && pwd -P) || return 1
    [ -d "$root_real/.agents/skills" ] || return 1
    mkdir -p "$state_real/operational-inbox" "$state_real/$id.inbox/handled" "$data_real/$id" || return 1
    dirs=("$state_real/operational-inbox" "$state_real/$id.inbox" "$data_real/$id" "$root_real/.agents/skills")
    ;;
  esac
  for d in "${dirs[@]}"; do
    out="$out--add-dir $(shell_quote "$d") "
  done
  printf '%s' "$out"
}

resolved_existing_dir() {
  local path=$1
  [ -d "$path" ] || {
    echo "error: firstmate home does not exist or is not a directory: $path" >&2
    return 1
  }
  cd "$path" && pwd -P
}

path_is_ancestor_of() {
  local ancestor=$1 path=$2
  [ -n "$ancestor" ] || return 1
  [ -n "$path" ] || return 1
  [ "$ancestor" != "$path" ] || return 1
  case "$path" in
  "$ancestor"/*) return 0 ;;
  esac
  return 1
}

validate_firstmate_home_for_spawn() {
  local id=$1 home=$2 abs_home abs_active_home abs_root marker_id
  abs_home=$(resolved_existing_dir "$home") || return 1
  abs_active_home=$(resolved_existing_dir "$FM_HOME")
  abs_root=$(resolved_existing_dir "$FM_ROOT")
  if [ "$abs_home" = "/" ]; then
    echo "error: secondmate home cannot be the filesystem root: $home" >&2
    return 1
  fi
  if [ "$abs_home" = "$abs_active_home" ]; then
    echo "error: secondmate home cannot be the active firstmate home: $home" >&2
    return 1
  fi
  if [ "$abs_home" = "$abs_root" ]; then
    echo "error: secondmate home cannot be the firstmate repo: $home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_active_home" "$abs_home"; then
    echo "error: secondmate home cannot be inside the active firstmate home: $home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_root" "$abs_home"; then
    echo "error: secondmate home cannot be inside the firstmate repo: $home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_home" "$abs_active_home"; then
    echo "error: secondmate home cannot be an ancestor of the active firstmate home: $home" >&2
    return 1
  fi
  if path_is_ancestor_of "$abs_home" "$abs_root"; then
    echo "error: secondmate home cannot be an ancestor of the firstmate repo: $home" >&2
    return 1
  fi
  validate_firstmate_operational_dirs "$abs_home" "$abs_active_home" "$abs_root" || return 1
  if [ ! -f "$abs_home/$SUB_HOME_MARKER" ]; then
    echo "error: firstmate home $home is not a seeded secondmate home" >&2
    return 1
  fi
  marker_id=$(cat "$abs_home/$SUB_HOME_MARKER" 2>/dev/null || true)
  if [ "$marker_id" != "$id" ]; then
    echo "error: firstmate home $home is marked for secondmate ${marker_id:-unknown}, expected $id" >&2
    return 1
  fi
  if [ ! -f "$abs_home/AGENTS.md" ]; then
    echo "error: $home is not a firstmate home (missing AGENTS.md)" >&2
    return 1
  fi
  if [ ! -d "$abs_home/bin" ]; then
    echo "error: $home is not a firstmate home (missing bin/)" >&2
    return 1
  fi
  printf '%s\n' "$abs_home"
}

validate_firstmate_operational_dirs() {
  local abs_home=$1 abs_active_home=$2 abs_root=$3 name dir abs_dir
  for name in data state config projects; do
    dir="$abs_home/$name"
    if [ -L "$dir" ] && [ ! -e "$dir" ]; then
      echo "error: secondmate $name directory must resolve inside the secondmate home: $dir" >&2
      return 1
    fi
    if [ -d "$dir" ]; then
      abs_dir=$(cd "$dir" && pwd -P)
    elif [ -e "$dir" ]; then
      echo "error: secondmate $name path is not a directory: $dir" >&2
      return 1
    else
      abs_dir="$abs_home/$name"
    fi
    if ! path_is_ancestor_of "$abs_home" "$abs_dir"; then
      echo "error: secondmate $name directory must resolve inside the secondmate home: $dir" >&2
      return 1
    fi
    if [ "$abs_dir" = "$abs_active_home" ] || path_is_ancestor_of "$abs_active_home" "$abs_dir"; then
      echo "error: secondmate $name directory cannot be inside the active firstmate home: $dir" >&2
      return 1
    fi
    if [ "$abs_dir" = "$abs_root" ] || path_is_ancestor_of "$abs_root" "$abs_dir"; then
      echo "error: secondmate $name directory cannot be inside the firstmate repo: $dir" >&2
      return 1
    fi
  done
}

if [ "$KIND" = secondmate ]; then
  if [ -z "$FIRSTMATE_HOME" ] && { [ -e "$STATE/$ID.meta" ] || [ -L "$STATE/$ID.meta" ]; }; then
    fm_backlog_record_present "$STATE/$ID.meta" "task record" "$STATE" || {
      echo "error: secondmate task record is unsafe: $FM_BACKLOG_TRANSITION_ERROR" >&2
      exit 1
    }
    FIRSTMATE_HOME=$(grep '^home=' "$STATE/$ID.meta" | cut -d= -f2- || true)
  fi
  if [ -z "$FIRSTMATE_HOME" ]; then
    FIRSTMATE_HOME=$(secondmate_registry_value "$ID" home || true)
  fi
fi

if [ "$KIND" = secondmate ]; then
  [ -n "$FIRSTMATE_HOME" ] || {
    echo "error: no firstmate home supplied or registered for $ID" >&2
    exit 1
  }
  PROJ_ABS=$(validate_firstmate_home_for_spawn "$ID" "$FIRSTMATE_HOME")
  if [ -e "$DATA/secondmates.md" ] || [ -L "$DATA/secondmates.md" ]; then
    if ! secondmate_registry_validate_bindings "$DATA/secondmates.md" resolve_path "$ID" "$FIRSTMATE_HOME"; then
      echo "error: $SECONDMATE_REGISTRY_ERROR" >&2
      exit 1
    fi
    SECONDMATE_PROJECTS=$SECONDMATE_REGISTRY_MATCH_PROJECTS
  fi
  WT="$PROJ_ABS"
  # Local-HEAD sync: before launch, fast-forward this secondmate's worktree to the
  # PRIMARY checkout's current default-branch commit, so a freshly spawned or
  # recovery-respawned secondmate always runs the primary's version (AGENTS.md
  # spawn section). Purely local - no fetch: the home is a worktree of this same
# repo and already holds the commit. The same guarded path can reconcile a clean
# divergence already present at the target; a dirty, uniquely diverged, or
# wrong-branch home is left untouched and launches as-is. The agent re-reads
  # AGENTS.md fresh on launch, so no nudge is needed here.
  # On a remote host this spawn is the host-local leg of a launch whose parent has
  # already synced the home to ITS primary commit, and $FM_ROOT here is only that
  # host's own Firstmate copy; syncing again would target the wrong checkout, so
  # the caller turns this step off (bin/fm-remote-secondmate-control.sh).
  if [ "${FM_SKIP_SECONDMATE_SYNC:-0}" = 1 ]; then
    :
  elif sm_primary_head=$(primary_head_commit "$FM_ROOT"); then
    sm_ff_out=$(ff_target "$PROJ_ABS" "secondmate $ID" "$sm_primary_head" yes yes "$ID" "$STATE" 2>&1 || true)
    printf '%s\n' "$sm_ff_out" | sed -n '/^FACTORY_DEFAULTS:/p' >&2
    case "$sm_ff_out" in
    *': skipped:'*)
      sm_ff_line=$(first_line "$sm_ff_out")
      sm_ff_prefix="secondmate $ID: skipped: "
      sm_ff_reason=${sm_ff_line#"$sm_ff_prefix"}
      echo "warning: secondmate $ID sync skipped before launch: $sm_ff_reason" >&2
      ;;
    esac
  else
    echo "warning: secondmate $ID sync skipped before launch: primary default-branch commit cannot be resolved" >&2
  fi
  mkdir -p "$PROJ_ABS/state" || {
    echo "error: could not create secondmate state directory for $PROJ_ABS" >&2
    exit 1
  }
  if [ "${FM_SKIP_SECONDMATE_INHERIT:-0}" != 1 ]; then
    CONFIG_INHERIT_LOCK=$(fm_config_inherit_lock_path "$PROJ_ABS") || {
      echo "error: could not resolve secondmate inheritance lock for $PROJ_ABS" >&2
      exit 1
    }
    if ! fm_lock_acquire_wait "$CONFIG_INHERIT_LOCK"; then
      echo "error: could not acquire secondmate inheritance lock for $PROJ_ABS" >&2
      exit 1
    fi
    CONFIG_INHERIT_LOCK_HELD=1
    # Inheritance propagation: push the primary-authoritative live-safe local inheritance
    # surface into this secondmate home (fm-config-inherit-lib.sh).
    FM_CONFIG_INHERIT_LIVE=1 \
      propagate_secondmate_inheritance "$FM_HOME" "$PROJ_ABS" "$CONFIG" "$DATA" ||
      echo "warning: secondmate $ID inheritance failed for $PROJ_ABS" >&2
  fi
  if [ "$HARNESS" = codex ] && [ "$RAW_LAUNCH" = 0 ]; then
    CODEX_CONTEXT_FLAGS=$(codex_launch_flags "$PROJ_ABS/config" "$PROJ_ABS") || exit 1
  fi
  if [ -f "$PROJ_ABS/data/charter.md" ]; then
    BRIEF="$PROJ_ABS/data/charter.md"
  else
    BRIEF="$DATA/$ID/brief.md"
  fi
elif [ "$INSTALLATION" = 1 ]; then
  WT="$DATA/$ID/work"
  PROJ_ABS=$WT
  BRIEF="$DATA/$ID/brief.md"
  grep -qxF 'Installation audit: read-only' "$BRIEF" || { echo 'error: installation audit requires a matching --scout --installation brief' >&2; exit 1; }
elif [ "$KIND" = host ]; then
  [ ! -L "$DATA/$ID/host-paths" ] && [ -f "$DATA/$ID/host-paths" ] || { echo 'error: --host requires an fm-brief.sh --host path manifest' >&2; exit 1; }
  HOST_DECLARED=()
  while IFS= read -r host_path; do HOST_DECLARED+=("$host_path"); done < "$DATA/$ID/host-paths"
  HOST_TARGETS=$(fm_host_paths "${HOST_DECLARED[@]+"${HOST_DECLARED[@]}"}") || exit 1
  [ "$HOST_TARGETS" = "$(cat "$DATA/$ID/host-paths")" ] || { echo 'error: host path manifest changed resolution' >&2; exit 1; }
  if [ "${#HOST_PATHS[@]}" -gt 0 ]; then
    [ "$(fm_host_paths "${HOST_PATHS[@]}")" = "$HOST_TARGETS" ] || { echo 'error: --path disagrees with host brief' >&2; exit 1; }
  fi
  for host_path in "${HOST_DECLARED[@]}"; do
    grep -qxF -- "$host_path" "$DATA/$ID/brief.md" || { printf "error: host brief must declare authorized path on its own line: %s\nAllowed paths:\n%s\n" "$host_path" "$HOST_TARGETS" >&2; exit 1; }
  done
  WT="$DATA/$ID/work"
  PROJ_ABS=$WT
  BRIEF="$DATA/$ID/brief.md"
else
  [ "${#HOST_PATHS[@]}" -eq 0 ] || { echo 'error: --path requires --host' >&2; exit 2; }
  PROJ_ABS="$(cd "$(resolve_project_dir_arg "$PROJ")" && pwd)"
  WT=""
  BRIEF="$DATA/$ID/brief.md"
fi
if [ "$RELAUNCH" -eq 0 ] && [ "$KIND" != secondmate ] && [ "$KIND" != host ] && [ "$INSTALLATION" != 1 ] &&
  git -C "$PROJ_ABS" rev-parse --git-dir >/dev/null 2>&1 &&
  ! git -C "$PROJ_ABS" rev-parse --verify --quiet HEAD >/dev/null 2>&1; then
  echo "error: spawn refused: project $PROJ_ABS has no commit yet (unborn HEAD), so there is nothing to branch a worktree from; make one commit in the project, for example 'git -C $PROJ_ABS commit --allow-empty -m \"chore: initial commit\"', then spawn again" >&2
  exit 1
fi
# Category declarations are optional until the existing dispatch matrix opts in.
# Validate fresh dispatches only; relaunches already have a resolved profile.
if [ "$RELAUNCH" -eq 0 ] && [ "$KIND" != secondmate ] && [ -f "$CONFIG/crew-dispatch.json" ] && [ "${FM_MODEL_CATEGORY_OVERRIDE:-0}" != 1 ]; then
  [ -n "$DISPATCH_MATRIX" ] || DISPATCH_MATRIX=$(fm_dispatch_matrix "$CONFIG" "$DISPATCH_ARM") || {
    echo 'error: invalid dispatch matrix for this brief; fix config/crew-dispatch.json or skip with FM_MODEL_CATEGORY_OVERRIDE=1' >&2; exit 1
  }
  category_enabled=$(printf '%s\n' "$DISPATCH_MATRIX" | jq -r 'if ((.rules // []) | type) != "array" then error("invalid rules") else any((.rules // [])[]; has("category")) end' 2>/dev/null) || {
    echo 'error: invalid dispatch categories; fix config/crew-dispatch.json or skip with FM_MODEL_CATEGORY_OVERRIDE=1' >&2; exit 1;
  }
  if [ "$category_enabled" = true ]; then
    category=$(sed -n 's/^Dispatch category: //p' "$BRIEF" 2>/dev/null)
    rationale=$(sed -n 's/^Dispatch rationale: //p' "$BRIEF" 2>/dev/null)
    if printf '%s\n' "$DISPATCH_MATRIX" | jq -e 'has("diagnosis_scope")' >/dev/null 2>&1; then
      diagnosis_scope=$(sed -n 's/^Dispatch diagnosis scope: //p' "$BRIEF" 2>/dev/null)
      if ! printf '%s\n' "$DISPATCH_MATRIX" | jq -e --arg scope "$diagnosis_scope" --arg category "$category" '
        . as $config |
        ([.rules[]?.category] + (if has("default") then ["default"] else [] end)) as $categories |
        ($config.diagnosis_scope | type == "object") and
        (["bounded", "long", "ambiguous"] | all(.[]; . as $s |
          $config.diagnosis_scope[$s] as $c | ($c | type == "string") and ($categories | index($c) != null))) and
        ($scope == "not-diagnostic" or
          ((["bounded", "long", "ambiguous"] | index($scope)) != null and $config.diagnosis_scope[$scope] == $category))
      ' >/dev/null 2>&1; then
        echo 'error: invalid diagnosis_scope mapping or scope/category mismatch; record bounded, long, ambiguous, or not-diagnostic; skip with FM_MODEL_CATEGORY_OVERRIDE=1' >&2; exit 1
      fi
    fi
    if ! printf '%s\n' "$DISPATCH_MATRIX" | jq -e --arg category "$category" --arg harness "$HARNESS" --arg model "$MODEL" --arg effort "$EFFORT" --arg rationale "$rationale" '
      (if $category == "default" and has("default") then [{use: .default}] else [.rules[] | select(.category == $category)] end) as $rules |
      ($category | test("^[a-z0-9-]+$")) and ($rules | length == 1) and
      (($rules[0].reason_required // false) != true or ($rationale | test("[^[:space:]]"))) and
      (($rules[0].use | if type == "array" then . else [.] end) |
        any(.[]; .harness == $harness and ((.model // "") == "" or .model == $model) and
          ((.effort // "") == "" or .effort == $effort)))
    ' >/dev/null 2>&1; then
      fm_spawn_permission_wait dispatch-profile 'The configured dispatch profile refused the request.' || exit 1
      echo 'error: dispatch category, rationale or profile mismatch; correct the brief/profile or skip with FM_MODEL_CATEGORY_OVERRIDE=1' >&2
      exit 1
    fi
    # A pilot unit launches in the arm the ledger assigned it, and a scoped
    # unit only with its failing tests, files and done criterion.
    if [ -n "$DISPATCH_ARM" ] && [ "$(FM_HOME=$FM_HOME FM_CONFIG_OVERRIDE=$CONFIG FM_DATA_OVERRIDE=$DATA python3 -I "$SCRIPT_DIR/fm-pilot.py" arm-of "$ID" 2>/dev/null)" != "$DISPATCH_ARM" ]; then
      echo "error: the brief's Dispatch arm '$DISPATCH_ARM' is not the arm the pilot ledger assigned to $ID; scaffold it with bin/fm-brief.sh --arm" >&2
      exit 1
    fi
    if [ "$category" = scoped ] && ! FM_HOME=$FM_HOME FM_CONFIG_OVERRIDE=$CONFIG FM_DATA_OVERRIDE=$DATA python3 -I "$SCRIPT_DIR/fm-pilot.py" check-unit "$BRIEF"; then
      echo 'error: a scoped unit needs its plan'"'"'s failing tests, files and done criterion in the brief' >&2
      exit 1
    fi
    if ! printf '%s\n' "$DISPATCH_MATRIX" | jq -e 'has("diagnosis_scope")' >/dev/null 2>&1; then
      echo 'warning: dispatch matrix has no diagnosis_scope mapping; diagnostic categories are not validated' >&2
    fi
  elif printf '%s\n' "$DISPATCH_MATRIX" | jq -e 'has("diagnosis_scope")' >/dev/null 2>&1; then
    echo 'error: diagnosis_scope requires categorized rules; skip with FM_MODEL_CATEGORY_OVERRIDE=1' >&2; exit 1
  else
    echo 'warning: dispatch matrix has no diagnosis_scope mapping; diagnostic categories are not validated' >&2
  fi
fi
# Without categories the caller still selects difficulty and both axes.
# Ambient harness defaults do not encode the task's difficulty.
if [ "$RELAUNCH" -eq 0 ] && [ "$KIND" != secondmate ] && [ -f "$BRIEF" ] && [ "${FM_MODEL_CATEGORY_OVERRIDE:-0}" != 1 ]; then
  case "$EFFORT" in low|medium|high|xhigh|max) ;; *) echo 'error: pass a concrete --effort selected for the task; skip with FM_MODEL_CATEGORY_OVERRIDE=1' >&2; exit 1 ;; esac
  [ -n "$MODEL" ] && [ "$MODEL" != default ] || { echo 'error: pass a concrete --model selected for the task; skip with FM_MODEL_CATEGORY_OVERRIDE=1' >&2; exit 1; }
  [ -n "$(model_flag_for_harness "$HARNESS" "$MODEL")" ] && [ -n "$(effort_flag_for_harness "$HARNESS" "$EFFORT" "$MODEL")" ] || {
    echo 'error: this harness cannot pass the selected model and effort; choose a supported profile or skip with FM_MODEL_CATEGORY_OVERRIDE=1' >&2; exit 1;
  }
fi
unset FM_MODEL_CATEGORY_OVERRIDE
if [ "$DURING_PAUSE" = 1 ]; then
  FM_ORDER_PAUSE_EPOCH="$order_pause_epoch" FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$SCRIPT_DIR/fm-pause-general.sh" allow-task "$ID" || exit $?
fi
# Line 1 is the project; the NUL-separated rest is this invocation's arguments.
# The cause and the ledger wait carry the same one-line reason.
spawn_defer_marker() {  # <reason> <project-limit|null> [cause] [fact]
  if [ "$spawn_replaying" -eq 1 ]; then
    # This reservation already verified the saved invocation. Keep its bytes
    # and only refresh the admission owner's diagnosis.
    if [ "$(cat "$STATE/$ID.spawn-deferred.reason" 2>/dev/null)" != "$1" ]; then
      printf '%s\n' "$1" > "$STATE/$ID.spawn-deferred.reason" ||
        printf 'warning: could not refresh the saved deferral cause for %s\n' "$ID" >&2
    fi
    fm_dispatch_wait_record "$ID" "${3:-capacity}" "${4:-capacity}" "$1" || return $?
    printf 'deferred: %s\n' "$1" >&2
    return 0
  fi
  { printf '%s\n' "$PROJ_ABS"; printf '%s\0' "${SPAWN_ARGS[@]}"; } > "$STATE/$ID.spawn-deferred" || return 1
  printf '%s\n' "$1" > "$STATE/$ID.spawn-deferred.reason" || return 1
  fm_dispatch_wait_record "$ID" "${3:-capacity}" "${4:-capacity}" "$1" || return 1
  [ ! -e "$CONFIG/fleet-ledger" ] || jq -cn --arg reason "$1" --argjson limit "$2" \
    '{source:"spawn-deferred",project_limit:$limit,reason:$reason}' | FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG \
    "$SCRIPT_DIR/fm-fleet-ledger.sh" entity task.dispatch_wait "$ID" >/dev/null 2>&1 || true
}
spawn_replaying=0
if [ "${FM_AUTODISPATCH:-0}" = 1 ] && [ "${FM_SPAWN_DEFERRED_RETRY:-0}" = 1 ]; then
  # A cancelled or replaced invocation no longer gives this retry ownership.
  if [ ! -f "$STATE/$ID.spawn-deferred" ] || [ -L "$STATE/$ID.spawn-deferred" ] ||
     ! { printf '%s\n' "$PROJ_ABS"; printf '%s\0' "${SPAWN_ARGS[@]}"; } | cmp -s "$STATE/$ID.spawn-deferred" - ||
     fm_autodispatch_paused "$STATE"; then
    echo "deferred: the saved dispatch of $ID changed or is paused" >&2
    exit 75
  fi
  spawn_replaying=1
fi
# Read live home capacity for each fresh worker, never the watcher's cached
# document. Paced admission owns the task-set lock until launch submission.
pace_lane_launch=0
if [ "$quota_resume" = 1 ]; then
  fm_codex_weekly_is "$STATE" available || {
    echo "deferred: task $ID waits for a fresh Codex weekly balance above the floor" >&2
    exit 75
  }
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" FM_PROJECTS_OVERRIDE="$PROJECTS" \
    FM_GOVERNOR_OWNER="$ID" bash "$SCRIPT_DIR/fm-capacity.sh" --admit --task-brief "$BRIEF" >/dev/null || exit $?
fi
if [ "$RELAUNCH" -eq 0 ] && { [ "$KIND" = ship ] || [ "$KIND" = scout ]; }; then
  spawn_capacity_rc=0
  fm_diag_flow_step capacity 2>/dev/null || :
  spawn_capacity_command=(bash "$SCRIPT_DIR/fm-capacity.sh" --admit --task-brief "$BRIEF")
  if [ "$spawn_replaying" -eq 1 ]; then
    spawn_capacity_command=(fm_run_timed 90 "${spawn_capacity_command[@]}")
  fi
  spawn_capacity_err=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_PROJECTS_OVERRIDE="$PROJECTS" FM_GOVERNOR_OWNER="$ID" "${spawn_capacity_command[@]}" 2>&1 >/dev/null) || spawn_capacity_rc=$?
  [ -z "$spawn_capacity_err" ] || printf '%s\n' "$spawn_capacity_err" >&2
  if [ "$spawn_capacity_rc" -ne 0 ]; then
    if [ "$spawn_capacity_rc" -eq 75 ]; then
      fm_diag_resource_reason "$spawn_capacity_err" 2>/dev/null || :
      spawn_defer_marker "$(printf '%s\n' "$spawn_capacity_err" | sed -n 's/^deferred: .* does not admit another lane: //p' | head -n 1)" null || exit 1
      if fm_general_pause_applies "$STATE" "$ID"; then
        echo "deferred: general pause covers $ID. For an order to work during this pause, dispatch this task with --during-pause." >&2
      fi
      echo "deferred: task $ID was not launched and its backlog item stays queued; the watcher will wake dispatch when capacity is available" >&2
    elif [ "$spawn_replaying" -eq 1 ]; then
      spawn_defer_marker "capacity check unavailable (exit $spawn_capacity_rc)" null internal capacity-reader || exit 1
      exit 75
    fi
    exit "$spawn_capacity_rc"
  fi
  [ ! -f "$CONFIG/lane-capacity" ] || pace_lane_launch=1
  if [ "$HARNESS" = codex ] && [ "$RAW_LAUNCH" -eq 0 ] && command -v quota-axi >/dev/null 2>&1; then
    if spawn_quota=$(fm_run_timed 5 quota-axi --json --provider codex --no-credential-refresh \
      --max-age "${FM_DISPATCH_QUOTA_RECHECK_SECONDS}s" 2>/dev/null </dev/null) &&
      fm_quota_codex_weekly_low <<< "$spawn_quota" &&
      ! { fm_codex_weekly_read "$STATE" && [ "$FM_CODEX_WEEKLY_LAST" = low ] && fm_quota_floor_ordered "$STATE"; }; then
      quota_reason="Codex weekly quota is at or below ${FM_QUOTA_WEEKLY_FLOOR:-6}% remaining"
      spawn_defer_marker "$quota_reason" null capacity codex-weekly-quota || exit 1
      printf 'deferred: %s; task %s stays queued with its selected profile\n' "$quota_reason" "$ID" >&2
      exit 75
    fi
  fi
  # Pilot units pass the per-provider pace governor (bin/fm-pilot.py pace):
  # over pace it lowers the effort first, then defers self-repair before plan
  # points; it gates only this fresh launch, never a running unit.
  if [ -n "$DISPATCH_ARM" ]; then
    pilot_work=$(sed -n 's/^Dispatch work: *//p' "$BRIEF" 2>/dev/null | head -n 1)
    pilot_provider=$(fm_quota_provider_for_harness "$HARNESS" 2>/dev/null || printf '%s' "$HARNESS")
    pilot_rc=0
    pilot_pace=$(FM_HOME=$FM_HOME FM_CONFIG_OVERRIDE=$CONFIG FM_DATA_OVERRIDE=$DATA python3 -I "$SCRIPT_DIR/fm-pilot.py" pace --provider "$pilot_provider" --arm "$DISPATCH_ARM" \
      --work "${pilot_work:-plan}" --effort "$EFFORT" 2>&1) || pilot_rc=$?
    pilot_verdict=$(printf '%s\n' "$pilot_pace" | sed -n 's/^verdict: //p' | head -n 1)
    if [ "$pilot_rc" -eq 75 ]; then
      pilot_reason="pace governor: $(printf '%s\n' "$pilot_pace" | sed -n 's/^reason: //p' | head -n 1) ($pilot_provider, $DISPATCH_ARM arm)"
      spawn_defer_marker "$pilot_reason" null capacity pace-governor || exit 1
      printf 'deferred: %s; task %s stays queued with its selected profile\n' "$pilot_reason" "$ID" >&2
      exit 75
    elif [ "$pilot_rc" -ne 0 ]; then
      printf 'warning: pace governor unavailable (%s); launching as selected\n' "$(printf '%s' "$pilot_pace" | tail -n 1)" >&2
    elif [ "$pilot_verdict" = lower-effort ]; then
      pilot_effort=$(printf '%s\n' "$pilot_pace" | sed -n 's/^effort: //p' | head -n 1)
      printf 'pace governor: %s over pace; effort %s -> %s\n' "$pilot_provider" "$EFFORT" "$pilot_effort" >&2
      EFFORT=$pilot_effort
    fi
  fi
fi

spawn_project_capacity_unavailable() {  # <ordinary refusal>
  if [ "$spawn_replaying" -eq 1 ]; then
    spawn_defer_marker 'project capacity unavailable: cannot count workers under reservation' "$SPAWN_PROJECT_CAPACITY" internal capacity-reader || exit 1
    printf 'deferred: project capacity cannot be verified (%s); the saved dispatch stays queued\n' "$FM_PROJECT_CAPACITY_ERROR" >&2
    exit "$FM_PROJECT_CAPACITY_DEFER_EXIT"
  fi
  printf 'error: %s (%s)\n' "$1" "$FM_PROJECT_CAPACITY_ERROR" >&2
  exit 1
}

# Project capacity admission (bin/fm-project-capacity-lib.sh owns the
# declaration, what holds a place, and why this is race-safe). A fresh worker
# for a project whose declared capacity is already held is deferred here, before
# any brief render, endpoint, worktree, record, or backlog move exists, so the
# deferral leaves the task exactly as queued as it was. A relaunch replaces a
# worker that already holds a place, and a secondmate is not a worker.
SPAWN_PROJECT_CAPACITY=
if [ "$RELAUNCH" -eq 0 ] && [ "$KIND" != secondmate ] && [ "$KIND" != host ] && [ "$INSTALLATION" != 1 ]; then
  SPAWN_CAPACITY_CONFIG=$(fm_project_capacity_config_dir "$FM_HOME" "$CONFIG") || {
    echo "error: could not resolve the root Firstmate home that declares project capacity for $PROJ_ABS" >&2
    exit 1
  }
  if ! fm_project_capacity_lookup "$SPAWN_CAPACITY_CONFIG" "$(basename "$PROJ_ABS")"; then
    echo "error: spawn refused: the project capacity declaration is unreadable ($FM_PROJECT_CAPACITY_ERROR); fix it so the captain's worker limits are known (docs/configuration.md \"Project capacity\")" >&2
    exit 1
  fi
  SPAWN_PROJECT_CAPACITY=$FM_PROJECT_CAPACITY
fi
if [ "$RELAUNCH" -eq 0 ] && [ "$KIND" != secondmate ] && [ "$KIND" != host ] && [ "$INSTALLATION" != 1 ]; then
  fm_diag_flow_step reservation 2>/dev/null || :
  SPAWN_TREEHOUSE_PROJECT_LOCK=$(fm_treehouse_project_lock_path "$PROJ_ABS") || {
    echo "error: could not resolve the shared Treehouse project lock for $PROJ_ABS" >&2
    exit 1
  }
  if ! fm_lock_try_acquire "$SPAWN_TREEHOUSE_PROJECT_LOCK"; then
    if [ "${FM_AUTODISPATCH:-0}" = 1 ] && { [ -d "$SPAWN_TREEHOUSE_PROJECT_LOCK" ] || [ -n "${FM_LOCK_HELD_PID:-}" ]; }; then
      printf '%s\n' "$SPAWN_TREEHOUSE_PROJECT_LOCK" > "$STATE/.autodispatch-lock-$ID" || exit 1
      if [ "${FM_SPAWN_DEFERRED_RETRY:-0}" = 1 ]; then
        echo "deferred: another Treehouse slot allocation or return is in progress for $ID" >&2
      fi
      exit 76
    fi
    echo "error: another Treehouse slot allocation or return is in progress for $PROJ_ABS; refusing to race it" >&2
    exit 1
  fi
  SPAWN_TREEHOUSE_PROJECT_LOCK_HELD=1
fi
# shellcheck source=bin/fm-treehouse-reservations-lib.sh
. "$SCRIPT_DIR/fm-treehouse-reservations-lib.sh"
if [ -n "$SPAWN_PROJECT_CAPACITY" ]; then
  if ! fm_project_capacity_occupants "$SPAWN_TREEHOUSE_PROJECT_LOCK" "$PROJ_ABS" "$STATE" "$ID"; then
    spawn_project_capacity_unavailable "spawn refused: project $(basename "$PROJ_ABS") declares a capacity of $SPAWN_PROJECT_CAPACITY, but this machine's task records cannot all be read to count it"
  fi
fi
# A failed inventory can defer a verified replay without touching leases.
# With a readable inventory, protect recorded copies even if every place is held.
if [ "$SPAWN_TREEHOUSE_PROJECT_LOCK_HELD" = 1 ]; then
  fm_treehouse_reserve_existing_slots "$PROJ_ABS" "$STATE" || {
    echo "error: cannot reserve existing task copies for $PROJ_ABS; refusing to allocate another" >&2
    exit 1
  }
fi
if [ -n "$SPAWN_PROJECT_CAPACITY" ] && [ "$FM_PROJECT_CAPACITY_OCCUPANTS" -ge "$SPAWN_PROJECT_CAPACITY" ]; then
  spawn_defer_marker "project $(basename "$PROJ_ABS") admits $SPAWN_PROJECT_CAPACITY worker(s) at once on this machine and $FM_PROJECT_CAPACITY_OCCUPANTS already hold a place" "$SPAWN_PROJECT_CAPACITY" || exit 1
  echo "deferred: project $(basename "$PROJ_ABS") admits $SPAWN_PROJECT_CAPACITY worker(s) at once on this machine ($FM_PROJECT_CAPACITY_FILE) and $FM_PROJECT_CAPACITY_OCCUPANTS already hold a place ($FM_PROJECT_CAPACITY_OCCUPANT_IDS); task $ID was not launched and its backlog item stays queued - the watcher will wake dispatch when capacity is available" >&2
  exit "$FM_PROJECT_CAPACITY_DEFER_EXIT"
fi
[ -f "$BRIEF" ] || {
  echo "error: task $ID has no brief at inaccessible data path $BRIEF" >&2
  exit 1
}
# Backlog preflight (bin/fm-backlog-transition-lib.sh). This spawn is about to
# become the sole owner of the row's In-flight transition, so prove the row is
# transitionable BEFORE any endpoint, worktree, or record exists: a refusal here
# costs nothing to unwind, while the same refusal after publication would strand
# a live pane. The authoritative mutation still runs under the meta lock below.
SAVED_BRANCH=
SAVED_HEAD=
saved_record="$DATA/$ID/preserved-branch.json"
backlog_detail=
SOURCE_BRIEF=$BRIEF
# shellcheck disable=SC2016 # The launch template uses a literal substitution.
inline_brief_template='"$(__OPINPUT__ encode launch-brief < __BRIEF__)"'
if { [ "$KIND" = ship ] || [ "$KIND" = scout ]; } && [ "$INSTALLATION" != 1 ] &&
   [ ! -e "$saved_record" ] && [ ! -L "$saved_record" ]; then
  backlog_detail=--full
fi
FM_BACKLOG_CAPTURE_REVIEW=1 FM_BACKLOG_WAIT_ON_WORK_BUSY="$RELAUNCH" \
  fm_backlog_dispatch_preflight "$CONFIG" "$DATA" "$STATE" "$KIND" "$ID" "$RELAUNCH" ${backlog_detail:+"$backlog_detail"} || {
  backlog_preflight_rc=$?
  [ "$backlog_preflight_rc" -ne 78 ] || exit 78
  if [ "$spawn_replaying" -eq 1 ] || [ "${FM_AUTODISPATCH:-0}" = 1 ]; then
    case "$FM_BACKLOG_DISPATCH_WAIT" in
      dependency) dispatch_reason="Open dependency: $FM_BACKLOG_DISPATCH_FACT." ;;
      permission) dispatch_reason="Dispatch is held by $FM_BACKLOG_DISPATCH_FACT." ;;
      *) dispatch_reason='dispatch eligibility unavailable' ;;
    esac
    spawn_defer_marker "$dispatch_reason" null "$FM_BACKLOG_DISPATCH_WAIT" "$FM_BACKLOG_DISPATCH_FACT" || exit 1
  fi
  [ "$spawn_replaying" -ne 1 ] || exit 75
  exit 1
}
if [ -n "$FM_BACKLOG_DISPATCH_DOCUMENTS" ]; then
  case "$LAUNCH" in
    *__BRIEFDOORBELL__*|*"$inline_brief_template"*) ;;
    *) echo "error: reviewed dispatch for $ID requires a launch command that carries the pinned brief reference" >&2; exit 1 ;;
  esac
  BRIEF_SOURCE_DRAFT=$(mktemp "$DATA/$ID/.reviewed-source.XXXXXX") || exit 1
  jq -ej '.brief | strings' <<< "$FM_BACKLOG_DISPATCH_DOCUMENTS" >"$BRIEF_SOURCE_DRAFT" || exit 1
  BRIEF=$BRIEF_SOURCE_DRAFT
fi
if { [ "$KIND" = ship ] || [ "$KIND" = scout ]; } && [ "$INSTALLATION" != 1 ]; then
  if [ -e "$saved_record" ] || [ -L "$saved_record" ]; then
    if ! fm_preserved_branch_read "$saved_record" "$PROJ_ABS"; then
      echo "error: cannot verify the preserved branch record for $ID in $PROJ_ABS ($saved_record)" >&2
      exit 1
    fi
  else
    # Older closes left a backlog note and, for generated ship briefs,
    # changed the Setup command. They did not record a SHA.
    if [[ "$FM_BACKLOG_ROW_SHOWN_BODY" == *'Preserved work: preserved-branch:'* ]]; then
      saved_body=$(fm_backlog_decode_body <<< "$FM_BACKLOG_ROW_SHOWN_BODY") || exit 1
      SAVED_BRANCH=$(printf '%s\n' "$saved_body" |
        sed -n 's/^Preserved work: preserved-branch://p' | sed 's/; remaining:.*$//' | sort -u)
    elif [ "$KIND" = ship ]; then
      printf -v setup_branch '%q' "$BRANCH"
      if fm_brief_heading_body "$BRIEF" '# Setup' |
        grep -Fq "1. First action: create your branch: \`git checkout $setup_branch --\`"; then
        SAVED_BRANCH=$BRANCH
      fi
    fi
    legacy_ship_branch=
    if [ -n "$SAVED_BRANCH" ] && [ "$KIND" = ship ]; then
      legacy_ship_branch=$(sed -n 's/^Ship branch: //p' "$BRIEF" | head -n 1)
      legacy_ship_branch=${legacy_ship_branch:-$BRANCH}
    fi
    if [ -n "$SAVED_BRANCH" ] &&
       { ! git check-ref-format "refs/heads/$SAVED_BRANCH" ||
         { [ "$KIND" = ship ] && [ "$SAVED_BRANCH" != "$legacy_ship_branch" ]; }; }; then
      echo "error: ambiguous legacy preserved branch for $ID; check its backlog and brief" >&2
      exit 1
    fi
  fi
  if [ -n "$SAVED_BRANCH" ]; then
    if { [ "$BRANCH_PREFIX_SET" = 1 ] || [ "$RELAUNCH" = 1 ]; } &&
       [ -n "${BRANCH:-}" ] && [ "$SAVED_BRANCH" != "$BRANCH" ]; then
      echo "error: task $ID expects branch $BRANCH, but its saved branch is $SAVED_BRANCH" >&2
      exit 1
    fi
    BRANCH=$SAVED_BRANCH
    saved_tip=$(fm_preserved_branch_tip "$PROJ_ABS" "$SAVED_BRANCH") || {
      echo "error: missing preserved local branch $SAVED_BRANCH for $ID in $PROJ_ABS" >&2
      exit 1
    }
    if [ "$RELAUNCH" = 0 ] && [ -n "$SAVED_HEAD" ] && [ "$saved_tip" != "$SAVED_HEAD" ]; then
      echo "error: preserved branch $SAVED_BRANCH was saved at $SAVED_HEAD but now points to $saved_tip" >&2
      exit 1
    fi
    SAVED_HEAD=$saved_tip
    if [ "$LOCAL_BASE_SET" = 1 ] && [ "$LOCAL_BASE_COMMIT" != "$SAVED_HEAD" ]; then
      echo "error: local base pin $LOCAL_BASE_COMMIT disagrees with preserved branch $SAVED_BRANCH at $SAVED_HEAD" >&2
      exit 1
    fi
  fi
fi
if [ "$KIND" = ship ] || [ "$KIND" = scout ] || [ "$KIND" = host ]; then
  HERDR_LIFECYCLE_BRIEF_GUARD=$(fm_config_source_present "$CONFIG/herdr-lifecycle-spawn-guard") || exit 1
  if [ "$HERDR_LIFECYCLE_BRIEF_GUARD" = 1 ] && [ "$KIND" = host ]; then
    HERDR_LIFECYCLE_COMMAND=$(perl -ne '
      if (m{(bin/fm-herdr-lab\.sh|(?<![[:alnum:]_])herdr[[:space:]]+(?:session|server)[[:space:]]+(?:start|stop|delete|restart|reload-config|live-handoff)(?![[:alnum:]_-]))}) { print $1; exit }
    ' -- "$BRIEF")
    if [ -n "$HERDR_LIFECYCLE_COMMAND" ] && ! grep -Fq '# Herdr isolation - HARD SAFETY CONTRACT' "$BRIEF"; then
      echo "error: $BRIEF names the Herdr lifecycle command \`$HERDR_LIFECYCLE_COMMAND\` but lacks the Herdr isolation contract; regenerate it with bin/fm-brief.sh --herdr-lab" >&2
      exit 1
    fi
  fi
  if fm_brief_task_placeholders_present "$BRIEF"; then
    echo "error: $BRIEF still contains {TASK}, {FIRSTMATE_SPEC}, or {CAPTAIN_REQUIREMENTS}; fill ## Captain's intent and ## Firstmate spec, and generate ## Captain's requirements with fm-brief.sh --requirements before spawn" >&2
    exit 1
  fi
  if ! fm_brief_task_content_valid "$BRIEF"; then
    echo "error: $BRIEF must contain nonempty ## Captain's intent and ## Firstmate spec subsections (or an operational assignment or legacy # Task body) before spawn" >&2
    exit 1
  fi
  fm_brief_source_validate "$BRIEF" || exit 1
  # Inspect the filled spec, not the scaffold's general pre-publication rule.
  if fm_brief_task_heading_present "$BRIEF" "## Firstmate spec"; then
    CHANGED_INSTRUCTIONS=$(fm_brief_task_heading_body "$BRIEF" "## Firstmate spec")
  else
    CHANGED_INSTRUCTIONS=$(fm_brief_heading_body "$BRIEF" "# Task")
  fi
  if printf '%s\n' "$CHANGED_INSTRUCTIONS" | grep -E -- '(^|[^[:alnum:]_-])--changed([^[:alnum:]_-]|$)' | grep -Eiv '(^|[[:space:]])(no|never|do not|don.t)([[:space:]]|$)' >/dev/null &&
     ! grep -Ei '^(Publication task: yes|Outward effect: .*(publish|publication|publica|publicación|push))' "$BRIEF" >/dev/null; then
    echo "error: $BRIEF requests the --changed batch without a publication effect; use targeted tests and the project check, or declare the publication effect" >&2
    exit 1
  fi
  if ! fm_brief_task_heading_present "$BRIEF" "## Requested steps"; then
    echo "warning: $BRIEF has no ## Requested steps section; continuing legacy brief" >&2
  elif UNTRACED_STEPS=$(fm_brief_steps_untraced "$BRIEF") && [ -n "$UNTRACED_STEPS" ]; then
    echo "error: $BRIEF ## Requested steps has a step without the captain's words: $(printf '%s' "$UNTRACED_STEPS" | head -n 1); cite words that appear verbatim inside a «...» quote of ## Captain's intent, or remove the step, or ask the captain before adding it" >&2
    exit 1
  fi
  if ADDRESS_LINE=$(fm_brief_intent_address_line "$BRIEF"); then
    echo "error: $BRIEF ## Captain's intent has an operator-address line: $ADDRESS_LINE; write the captain's actual words without a Captain label or address before spawn, since the heading already records provenance" >&2
    exit 1
  fi
  if [ "$KIND" = ship ] && [ "$MODE" = no-mistakes ]; then
    if fm_brief_task_heading_present "$BRIEF" "## Captain's intent"; then
      CAPTAIN_INTENT=$(fm_brief_task_heading_body "$BRIEF" "## Captain's intent")
    elif fm_brief_task_heading_present "$BRIEF" "## Assignment provenance"; then
      echo "error: no-mistakes needs the captain's actual words for --intent; use the delivery path authorized for this Firstmate assignment" >&2
      exit 1
    else
      LEGACY_TASK_BODY=$(fm_brief_heading_body "$BRIEF" "# Task")
      CAPTAIN_INTENT=$(fm_brief_marked_captain_words "$LEGACY_TASK_BODY")
      if [ -z "$(printf '%s' "$CAPTAIN_INTENT" | tr -d '[:space:]')" ]; then
        echo "error: legacy mixed # Task brief has no provenance-marked captain words for no-mistakes --intent; add [captain] lines or migrate to ## Captain's intent and ## Firstmate spec" >&2
        exit 1
      fi
    fi
  fi
  if [ "$RELAUNCH" -eq 1 ]; then
    BASE_BRANCH=$(fm_meta_get "$RELAUNCH_META" base_branch)
  elif [ "$BASE_BRANCH_SET" -eq 1 ]; then
    [ -n "$BASE_BRANCH" ] || {
      echo "error: --base-branch requires a branch name" >&2
      exit 1
    }
    BASE_FORGE=$("$FM_ROOT/bin/fm-project-mode.sh" --forge "$(basename "$PROJ_ABS")") || exit 1
    fm_base_branch_valid "$BASE_BRANCH" "$MODE" "${BASE_FORGE:-none}" "fm-spawn.sh --base-branch" || exit 1
    if ! fm_brief_base_branches "$BRIEF" >/dev/null || fm_brief_base_branches "$BRIEF" | grep -vxF -- "$BASE_BRANCH" >/dev/null; then
      echo "error: $BRIEF must record Base branch: $BASE_BRANCH and no other Base branch line to spawn with --base-branch $BASE_BRANCH; scaffold it with bin/fm-brief.sh --base-branch $BASE_BRANCH" >&2
      exit 1
    fi
  elif fm_brief_base_branches "$BRIEF" >/dev/null; then
    echo "error: $BRIEF records a Base branch line but the spawn has no --base-branch; pass the brief's base with --base-branch or re-scaffold the brief without one" >&2
    exit 1
  fi
  # Use the existing launch-brief overlay for every worker kind, including
  # pre-scope briefs and relaunches. Charters never enter this worker path.
  BRIEF_DRAFT=$(mktemp "$DATA/$ID/.launch-brief.XXXXXX") || exit 1
  BRIEF=$BRIEF_DRAFT
  # shellcheck source=bin/fm-herdr-contract-lib.sh
  . "$SCRIPT_DIR/fm-herdr-contract-lib.sh"
  render_source_brief() {
    local replace_herdr=0 source=${BRIEF_SOURCE_DRAFT:-$SOURCE_BRIEF}
    # shellcheck disable=SC2016 # Match the literal helper variables in the brief.
    if [ "$KIND" != host ] && ! fm_brief_heading_body "$source" '# Herdr isolation - HARD SAFETY CONTRACT' | grep -Fq '"$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION"'; then
      fm_herdr_contract "$FM_ROOT" "$ID" || return
      printf '\n\n' || return
      replace_herdr=1
    fi
    # Retained briefs keep their original words on disk. Replace only stock
    # reporting instructions in the launch copy, outside task requirements
    # and quoted examples.
    python3 "$SCRIPT_DIR/fm-progress-note.py" "$source" "${FM_CONTROL_RELAUNCH_VERB:-}" |
    awk -v replace_herdr="$replace_herdr" -v quote="'" -v saved_branch="$SAVED_BRANCH" '
      {
        scan=$0
        sub(/^   ? ?/, "", scan)
        marker=substr(scan,1,1)
        count=0
        if (marker == "`" || marker == "~")
          while (substr(scan,count+1,1) == marker) count++
        was_fenced=fenced
        if (count >= 3) {
          rest=substr(scan,count+1)
          if (!fenced) { fenced=1; fence_marker=marker; fence_len=count }
          else if (marker == fence_marker && count >= fence_len && rest ~ /^[[:space:]]*$/) fenced=0
        }
        if (!was_fenced && /^# /) {
          skip=(replace_herdr && $0 == "# Herdr lifecycle declaration - NOT ENABLED")
          section=$0
          scaffold_tail=0
        }
        if (skip) next
        if (was_fenced || fenced) { print; next }
        if (section == "# Task" && /^## /) scaffold_tail=0
        if (section == "# Task" && $0 == "Report language: use the language of the request above; if it is unspecified, use the installation language. Carry it into the report, actions, and checks.")
          scaffold_tail=1
        if (scaffold_tail && (/^Deck address for report links: https?:\/\/[^[:space:]]+$/ ||
            $0 == "Deck address is not configured; use the manual report review path.")) next
        if (section == "# Setup") {
          if ($0 == "# Setup" && saved_branch != "") {
            print $0 "\nThe task worktree is already on preserved branch `" saved_branch "`. Continue work there."
            next
          }
          if (saved_branch != "" && /^1\. First action: create your branch: `git checkout /)
            next
          if ($0 == "This is a SCOUT task: deliver a written report, not a PR.")
            $0="This is a SCOUT task: deliver findings in the task record."
          if ($0 == "The task copy is disposable; teardown preserves local changes in a recoverable backup, but the report must stand alone.")
            sub(/, but the report must stand alone\.$/, ".")
        }
        if (section == "# Task-specific rules and paths" || section == "# Rules") {
          status_suffix=" --card-status " quote "{what is happening now}" quote "`"
          if (/^(Status command: )?`FM_(DATA_OVERRIDE|HOME)=/ && substr($0,length($0)-length(status_suffix)+1) == status_suffix)
            $0=substr($0,1,length($0)-length(status_suffix)) "`"
          if (/^ *Keep only reports, logs, and captures under `[^`]+`; outside the worktree, also write the status, card, and steering-inbox records authorized below\.$/)
            sub(/the status, card,/, "the status, progress,")
          if (index($0, "   The status command" quote "s `--card-status` also refreshes the card the captain" quote "s board shows") == 1 ||
              /^   Write `{what is happening now}` as one plain line of at most 120 characters/ ||
              $0 == "   Exit 3 means the status line was recorded but the card was not: never repeat the status line.") next
        }
        if (section == "# Definition of done") {
          if ($0 == "Cover the full requested scope, including the entire batch when one is assigned, before delivering the final report.")
            $0="Cover the full requested scope, including the entire batch when one is assigned."
          # Older scout scaffolds share these markers in the generated closing
          # section. The current worker contract owns delivery and review.
          if (/^Write findings to `[^`]+\/report\.md` with what you did, findings, evidence, recommendations and unresolved work\./)
            next
          if (/^Complete the requested host operation, verify its result, and write .+\/report\.md\.$/)
            $0="Complete the requested host operation and record the verified result."
          if ($0 == "Before writing the HTML, reread the Reports section of the worker contract, and before delivering it check the report yourself against that section" quote "s delivery list; no other reviewer is needed.") next
          if (/^If your deliverable is a visual artifact the captain will review and iterate on, use the lavish-axi rule: .*bin\/fm-procevent-lavish\.sh arm / ||
              $0 == "Lavish is unavailable (lavish-axi is missing or below its supported version floor); still deliver the required standalone HTML report, and ask firstmate to arrange any requested review.") next
          if ($0 == "Before reporting done, load `captain-hold-lifecycle` and pass its shared completion gate for the report and any visual review.")
            $0="Before reporting done, load `captain-hold-lifecycle` and record any outstanding decisions and follow-ups."
          if (/^When the report is complete, append `done \[at=<epoch>\]: \{one-line conclusion\}` to the status file and stop\.$/)
            $0="Report state done with the brief result and stop."
        }
        print
      }
    '
  }
  # shellcheck disable=SC2016 # Match the literal legacy scaffold text.
  {
    fm_brief_worker_role "$STATE" "$ID" "$FM_ROOT" "$DATA" &&
      printf '\n' &&
      printf 'Report author at launch: model=%s; reasoning effort=%s. Use these for reports you author; if either is default or changes later, verify the actual value before naming it.\n\n' "${MODEL:-default}" "${EFFORT:-default}" &&
      printf '# Current progress reporting contract\nThis supersedes earlier progress reporting instructions, including in a retained brief.\n' &&
      FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$DATA" "$SCRIPT_DIR/fm-tasks-axi.sh" progress-contract "$ID" &&
      printf '\n' &&
      (set -o pipefail; render_source_brief | sed '/^After filling intent, replace the requirements placeholder with the output of `fm-brief.sh --requirements <this-brief>`; bin\/fm-dod-lib.sh owns acceptance\.$/d; /^For complex work, list the independent deliverables and how they integrate in this spec before dispatch\.$/d') &&
      case "${FM_CONTROL_RELAUNCH_VERB:-}" in
        resume|relaunch) cat "$STATE/$ID.control-relaunch.note" ;;
      esac &&
      if [ -n "$FM_BACKLOG_DISPATCH_PLAN" ]; then
        printf '\n# Reviewed implementation plan\n%s\n' "$FM_BACKLOG_DISPATCH_PLAN"
      fi &&
      if [ "$KIND" = ship ] && [ "$MODE" = no-mistakes ]; then
        fm_brief_intent_overlay "$CAPTAIN_INTENT"
      fi
  } >"$BRIEF" || {
    echo "error: could not render current launch contract for $SOURCE_BRIEF" >&2
    exit 1
  }
  if [ -n "$BRIEF_SOURCE_DRAFT" ]; then
    rm -f -- "$BRIEF_SOURCE_DRAFT" || exit 1
    BRIEF_SOURCE_DRAFT=
  fi
fi

delivery_rigor_rank() { # <mode> -> 3 (most rigor) .. 1 (least); 0 = not a task mode
  case "$1" in
  no-mistakes) echo 3 ;;
  direct-PR) echo 2 ;;
  local-only) echo 1 ;;
  *) echo 0 ;;
  esac
}

# Brief/spawn delivery agreement, checked before any endpoint exists.
# fm-brief.sh records a ship brief's mode as a fixed "Delivery contract: mode=<mode>"
# line, with " forge=<forge>" appended on a bound forge. A spawn that disagrees
# would launch a worker whose instructions and whose recorded task delivery
# differ, which is the exact drift this contract prevents.
if [ "$KIND" = ship ]; then
  PROJ_NAME=$(basename "$PROJ_ABS")
  # The parser's own refusal reaches the operator here rather than being
  # discarded: an entry it refuses (an unknown forge token, or a forge on
  # local-only) resolves to no posture at all, and launching on the silent
  # default is how a mistyped forge would hand a Gerrit project the
  # pull-request contract.
  if ! STANDING_FORGE=$("$FM_ROOT/bin/fm-project-mode.sh" --forge "$PROJ_NAME" 2>/dev/null); then
    "$FM_ROOT/bin/fm-project-mode.sh" --forge "$PROJ_NAME" >/dev/null || true
    echo "error: $ID cannot launch: the registry entry for $PROJ_NAME does not resolve to a delivery posture (see the refusal above); correct data/projects.md and spawn again" >&2
    exit 1
  fi
  [ -n "$STANDING_FORGE" ] || STANDING_FORGE=none
  STANDING_MODE=$("$FM_ROOT/bin/fm-project-mode.sh" --raw "$PROJ_NAME" 2>/dev/null | cut -d' ' -f1) || STANDING_MODE=
  BRIEF_MODE=$(sed -n 's/^Delivery contract: mode=\([^ ]*\).*$/\1/p' "$BRIEF" | head -n 1)
  BRIEF_FORGE=$(sed -n 's/^Delivery contract: mode=[^ ]*.*[[:space:]]forge=\([^ ]*\).*$/\1/p' "$BRIEF" | head -n 1)
  [ -n "$BRIEF_FORGE" ] || BRIEF_FORGE=none
  BRIEF_BRANCH=$(sed -n 's/^Ship branch: //p' "$BRIEF" | head -n 1)
  if [ -n "$BRIEF_BRANCH" ]; then
    [ "$BRIEF_BRANCH" = "$BRANCH" ] || {
      echo "error: branch mismatch for $ID: the brief says branch=$BRIEF_BRANCH but this spawn selected branch=$BRANCH" >&2
      exit 1
    }
  elif [ "$BRANCH" != "fm/$ID" ]; then
    # A relaunch's branch comes from the meta record (--branch-prefix is refused
    # there), so a promoted scout whose brief never carried a Ship branch line
    # must relaunch on that recorded branch rather than be refused.
    if [ "$RELAUNCH" -eq 1 ]; then
      echo "warning: $BRIEF records no ship branch; relaunching on the task's recorded branch $BRANCH" >&2
    else
      echo "error: $BRIEF records no ship branch; regenerate it with --branch-prefix before spawning $BRANCH" >&2
      exit 1
    fi
  else
    echo "warning: $BRIEF records no ship branch; defaulting to legacy branch $BRANCH" >&2
  fi
  if [ -z "$BRIEF_MODE" ]; then
    echo "warning: $BRIEF records no delivery contract line (scaffolded before ship briefs recorded one); launching on the explicit --mode $MODE - confirm its definition of done matches" >&2
  elif [ "$BRIEF_MODE" != "$MODE" ]; then
    echo "error: delivery mismatch for $ID: the brief says mode=$BRIEF_MODE but this spawn passed --mode $MODE; correct the flag or re-scaffold the brief so the worker's instructions and the task record agree" >&2
    exit 1
  fi
  # A firstmate-repository contribution records its one-task publication consent
  # as an upstream-consent= token on that same line; like mode and forge, the
  # brief and the spawn flag must agree so the worker's contract and the task
  # record carry the same authority.
  BRIEF_CONSENT=$(sed -n 's/^Delivery contract: mode=[^ ]*.*[[:space:]]upstream-consent=\([^ ]*\).*$/\1/p' "$BRIEF" | head -n 1)
  if [ "$BRIEF_CONSENT" != "$UPSTREAM_CONSENT" ]; then
    echo "error: upstream-consent mismatch for $ID: $BRIEF records upstream-consent=${BRIEF_CONSENT:-none} but this spawn passed ${UPSTREAM_CONSENT:-none}; correct the flag or re-scaffold the brief so the worker's contract and the task record agree" >&2
    exit 1
  fi
  # The registered forge is the captain's confirmed binding (bin/fm-project-mode.sh)
  # and is never inferred here from a remote, host, or protocol. A brief that
  # disagrees with it would tell the worker to open a pull request a Gerrit
  # server does not have, or to publish a change to a forge that is not Gerrit.
  if [ "$BRIEF_FORGE" != "$STANDING_FORGE" ]; then
    if [ "$STANDING_FORGE" = none ]; then
      forge_scaffold="fm-brief.sh $ID $PROJ_NAME --mode $MODE"
    else
      forge_scaffold="fm-brief.sh $ID $PROJ_NAME --mode $MODE --forge $STANDING_FORGE"
    fi
    echo "error: forge mismatch for $ID: $PROJ_NAME is registered forge=$STANDING_FORGE but $SOURCE_BRIEF records forge=$BRIEF_FORGE; keep the filled ## Captain's intent and ## Firstmate spec bodies, remove $SOURCE_BRIEF, re-scaffold it with $forge_scaffold, then re-fill those two subsections, so the worker's publication matches the project's forge" >&2
    exit 1
  fi
  # Merge authority on a Gerrit forge is refused rather than quietly dropped, on
  # the captain's decision of 2026-09-15: a Code-Review+2 is a positive
  # attributed claim that a named human approved, and firstmate must not
  # manufacture one.
  if [ "$STANDING_FORGE" = gerrit ] && [ "$YOLO" = on ]; then
    echo "error: --yolo on is refused for $ID: $PROJ_NAME is registered forge=gerrit, where yolo is inactive because a Code-Review+2 is a positive attributed claim that a named human approved and firstmate must not manufacture one (captain's decision 2026-09-15); spawn with --yolo off" >&2
    exit 1
  fi
  # An external review tool uploads its own snapshot, so this task must never
  # push a task branch to the shared origin (docs/external-review-forge.md).
  # Every protection the captain configured is validated before any endpoint
  # exists, so a worker never launches without it.
  if [ "$STANDING_FORGE" = external ]; then
    if [ "$YOLO" = on ]; then
      echo "error: --yolo on is refused for $ID: $PROJ_NAME is registered forge=external, where firstmate can neither observe nor perform the review tool's approval or merge; spawn with --yolo off" >&2
      exit 1
    fi
    fm_external_review_adapter_body "$CONFIG" >/dev/null || exit 1
    fm_external_review_backup "$CONFIG" || exit 1
    EXTERNAL_REVIEW=1
    EXTERNAL_BACKUP_REMOTE=$FM_REVIEW_BACKUP_REMOTE
    EXTERNAL_BACKUP_PREFIX=$FM_REVIEW_BACKUP_PREFIX
    if [ -n "$EXTERNAL_BACKUP_REMOTE" ]; then
      fm_external_review_prefix_disjoint "$EXTERNAL_BACKUP_PREFIX" "$(fm_ship_branch_prefix "$BRANCH" "$ID")" || exit 1
      backup_urls=$(fm_external_review_remote_urls "$PROJ_ABS" "$EXTERNAL_BACKUP_REMOTE")
      if [ -z "$backup_urls" ]; then
        echo "error: $ID cannot launch: config/external-review-backup names the remote $EXTERNAL_BACKUP_REMOTE, which $PROJ_ABS does not have; add it with git remote add, or remove the file to ship without a backup" >&2
        exit 1
      fi
      shared_urls=$(fm_external_review_remote_urls "$PROJ_ABS" origin)
      if [ -n "$shared_urls" ] && printf '%s\n' "$backup_urls" | grep -Fqx -f <(printf '%s\n' "$shared_urls"); then
        echo "error: $ID cannot launch: the backup remote $EXTERNAL_BACKUP_REMOTE points at the project's shared origin; a durable copy must go to storage only the captain controls" >&2
        exit 1
      fi
    fi
    fm_spawn_extension publisher-check external || exit 1
  fi
  # Self-repository publication gate (bin/fm-role-lib.sh): a ship task whose
  # project is firstmate's own repository may launch a publishing contract only
  # under an explicit grant - this home's maintainer scope in
  # config/firstmate-role, or this one task's recorded upstream consent. Every
  # other project passes through unchanged; local-only publishes nothing and
  # never reaches this gate unless its brief declares an outward effect
  # (bin/fm-brief.sh --effect), which may publish.
  if [ "$MODE" != local-only ] || grep -q '^Outward effect: ' "$BRIEF" 2>/dev/null; then
    gate_rc=0
    fm_role_gate_self_publish "$FM_HOME" "$CONFIG" "$PROJ_ABS" "$FM_ROOT" "$UPSTREAM_CONSENT" || gate_rc=$?
    case $gate_rc in
    0 | 2) ;;
    *)
      echo "error: spawn refused for $ID: $FM_ROLE_PUB_DENIAL" >&2
      echo "error: to let this home publish to ${FM_ROLE_PUB_TARGET:-that repository}, write 'maintainer ${FM_ROLE_PUB_TARGET:-<host>/<owner>/<repo>}' into $CONFIG/firstmate-role (docs/configuration.md \"Firstmate role\"), or pass --upstream-consent ${FM_ROLE_PUB_TARGET:-<host>/<owner>/<repo>} for this one task with the captain's explicit approval" >&2
      exit 1
      ;;
    esac
  fi
  # The registry holds the captain's standing posture, so dropping below it is
  # allowed (a current explicit captain instruction wins) but never silent. An
  # unregistered project resolves to the same no-mistakes standing default, which
  # is why the notice names the standing posture rather than the registry line. A
  # conditional policy is excluded: both of its legs are legitimate classifications.
  if [ -n "$STANDING_MODE" ] && [ "$STANDING_MODE" != no-mistakes-prod-only ] &&
    [ "$(delivery_rigor_rank "$MODE")" -lt "$(delivery_rigor_rank "$STANDING_MODE")" ]; then
    echo "notice: $ID ships mode=$MODE while the standing posture for $PROJ_NAME is $STANDING_MODE - less rigor than the captain's standing posture; proceed only on a current explicit captain instruction, a captain rule that makes the standing path unavailable, or an intake judgment you can state" >&2
  fi
  # The registered ship-branch prefix (bin/fm-project-mode.sh) is the captain's
  # answer to "should this project's branches read as firstmate-authored", so a
  # spawn that ships the legacy fm/ prefix past a registered override is
  # announced, not refused: the brief-vs-spawn agreement above already
  # guarantees the worker's instructions match the branch this spawn selected.
  STANDING_BRANCH=$("$FM_ROOT/bin/fm-project-mode.sh" --branch-prefix "$PROJ_NAME" 2>/dev/null) || STANDING_BRANCH=
  if [ "$BRANCH" != "$STANDING_BRANCH$ID" ]; then
    echo "notice: $ID ships branch=$BRANCH while $PROJ_NAME registers the ship-branch prefix '$STANDING_BRANCH' (branch $STANDING_BRANCH$ID) - the task's branch and PR will read as firstmate-authored; proceed only on a current explicit captain instruction or an intake judgment you can state" >&2
  fi
fi


# PROJ_ABS can still carry a symlinked path component (e.g. macOS's /tmp ->
# /private/tmp) when it came from the ship/scout branch's logical `pwd` above.
# Every backend's own current-path read (tmux's pane_current_path, herdr's
# foreground_cwd) can
# report the OS-level, physically-resolved cwd, so comparing it against a
# still-symlinked PROJ_ABS can misfire both ways: false-negative (the poll
# below never notices the pane left the project) or false-positive (the
# isolation guard refuses a spawn that never actually tangled). Canonicalize
# once here so every downstream comparison uses the same physical form
# (docs/herdr-backend.md "Known gaps").
PROJ_ABS_REAL=$(cd "$PROJ_ABS" 2>/dev/null && pwd -P) || PROJ_ABS_REAL="$PROJ_ABS"

real_path_or_raw() { # <path>
  local path=$1 real
  if real=$(cd "$path" 2>/dev/null && pwd -P); then
    printf '%s\n' "$real"
  else
    printf '%s\n' "$path"
  fi
}

# Session-provider container-ensure + task creation. tmux stays exactly as P1
# left it (same session-name / new-window sequence, see bin/backends/tmux.sh);
# a herdr spawn goes through the version-gated, workspace-per-HOME,
# tab-per-task sequence in bin/backends/herdr.sh instead (D4/D5 as refined by
# docs/herdr-backend.md's "workspace-per-home" pass, AGENTS.md task
# herdr-sm-spaces-k4). Both branches converge on the same $T ("target") string
# that every downstream operation (send/capture/kill) already treats as opaque
# per-backend routing (fm_backend_resolve_selector).

# True when <path> is an isolated worktree of the spawning project: a real
# directory that is its own worktree root, is not the spawning project itself,
# and does not share the project repository's common git dir. SPAWN_WT_TOP is
# left holding the worktree root the check read, and SPAWN_WT_REASON a short
# phrase naming why a rejected path failed, both for the refusal messages.
#
# The worktree-discovery poll below reads this same predicate, so it can never
# adopt a path the guard would then refuse. That matters because a pane's cwd
# read is a snapshot of whatever process is in the foreground: while `treehouse
# get` is still fetching and checking a slot out, it reports the REPOSITORY's
# primary checkout as its own cwd. That path differs from a linked spawning
# project, so a poll comparing only against the project accepted it, and the
# guard then refused a launch whose slot treehouse went on to create normally.
# A read like that is a transient, not a destination: the poll keeps waiting.
SPAWN_WT_TOP=
SPAWN_WT_REASON=
spawn_worktree_isolated() { # <path>
  local path=$1 wt_real wt_top_real wt_git_dir proj_common
  SPAWN_WT_TOP=
  SPAWN_WT_REASON=
  if [ "$KIND" = host ] || [ "$INSTALLATION" = 1 ]; then
    SPAWN_WT_TOP=$path
    fm_host_scratch_valid "$path" && return 0
    SPAWN_WT_REASON='it is not the exact host scratch directory'
    return 1
  fi
  wt_real=
  if ! wt_real=$(cd "$path" 2>/dev/null && pwd -P); then
    wt_real=
  fi
  if [ -z "$wt_real" ]; then
    SPAWN_WT_REASON="it is not a readable directory"
    return 1
  fi
  SPAWN_WT_TOP=$(git -C "$path" rev-parse --show-toplevel 2>/dev/null || true)
  # A path in no repository leaves the toplevel empty, and that empty value must
  # never reach `cd`: bash before 5.3 accepts `cd ""` as a successful no-op, so
  # it would resolve to fm-spawn's OWN cwd and report the path as a subdirectory
  # of whatever checkout firstmate happens to be running from.
  wt_top_real=
  if [ -n "$SPAWN_WT_TOP" ] && ! wt_top_real=$(cd "$SPAWN_WT_TOP" 2>/dev/null && pwd -P); then
    wt_top_real=
  fi
  if [ -z "$wt_top_real" ]; then
    SPAWN_WT_REASON="it is not inside a git worktree"
    return 1
  fi
  if [ "$wt_real" != "$wt_top_real" ]; then
    SPAWN_WT_REASON="it is a subdirectory of worktree root '$wt_top_real', not a worktree root"
    return 1
  fi
  if [ "$wt_real" = "$PROJ_ABS_REAL" ]; then
    SPAWN_WT_REASON="it is the spawning project itself"
    return 1
  fi
  # The primary checkout uses the repository's common git dir as its own git
  # dir. A linked spawning home has a different top-level, but the same common
  # dir, so comparing only the two working directories cannot protect primary.
  wt_git_dir=$(git -C "$path" rev-parse --absolute-git-dir 2>/dev/null) &&
    wt_git_dir=$(cd "$wt_git_dir" 2>/dev/null && pwd -P) || wt_git_dir=
  proj_common=$(git -C "$PROJ_ABS" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) &&
    proj_common=$(cd "$proj_common" 2>/dev/null && pwd -P) || proj_common=
  if [ -z "$wt_git_dir" ] || [ -z "$proj_common" ]; then
    SPAWN_WT_REASON="its git directory could not be resolved"
    return 1
  fi
  if [ "$wt_git_dir" = "$proj_common" ]; then
    SPAWN_WT_REASON="it is the repository's primary checkout (its git dir is the spawning project's common git dir)"
    return 1
  fi
  return 0
}

# The pane may wrap Treehouse's message across lines.
spawn_treehouse_pool_full() {  # <treehouse output>
  local joined
  joined=$(printf '%s' "$1" | tr -d '\r\n')
  case "$joined" in *"worktrees are in use"*) return 0 ;; *) return 1 ;; esac
}

spawn_treehouse_defer() {  # <treehouse output> <archive result>
  local joined cap reason diagnosis summary
  joined=$(printf '%s' "$1" | tr -d '\r\n')
  cap=$(printf '%s' "$joined" | sed -n 's/.*(max_trees = \([0-9][0-9]*\)).*/\1/p')
  reason='Treehouse pool is full'
  if diagnosis=$(FM_HOME="$FM_HOME" bash "$SCRIPT_DIR/fm-treehouse-diagnose.sh" "$PROJ_ABS" "$STATE"); then
    case "$diagnosis" in
      *$'\n'*) printf '%s\n' "${diagnosis%$'\n'*}" >&2 ;;
    esac
    summary=${diagnosis##*$'\n'}
    reason="$reason; ${summary#'error: Treehouse pool exhausted; '}"
  fi
  reason="$reason; project $(basename "$PROJ_ABS")${cap:+ (max_trees = $cap)} $2"
  spawn_defer_marker "$reason" null capacity treehouse-pool || exit 1
  SPAWN_TREEHOUSE_REFUSAL="deferred: $reason; task $ID stays queued"
  exit "$FM_PROJECT_CAPACITY_DEFER_EXIT"
}

spawn_endpoint_hint() { printf 'inspect window %s' "$T"; }

validate_spawn_worktree() { # <source> <inspect-target>
  local source=$1 inspect_target=$2
  if ! spawn_worktree_isolated "$WT"; then
    echo "error: $source did not yield an isolated worktree (resolved '$WT'; worktree root '${SPAWN_WT_TOP:-none}'; spawning project '$PROJ_ABS'); refusing to launch to avoid tangling the primary checkout. Inspect target $inspect_target" >&2
    exit 1
  fi
}

# A pooled slot whose only deviation is a submodule gitlink is stale, not dirty:
# an earlier refresh moved the superproject and left the submodule checkout on
# the pin the previous base recorded. The refusal still stands and this gate
# never touches the slot; it only names the cause, because "is not clean" while
# the operator's own `git status` reads clean gives neither a cause nor a remedy.
# A pin is only reported as stale when the commit the slot holds is already
# contained in one of the submodule's remotes. Anything that cannot be proven
# contained - an unpushed commit, a submodule with no remote, a git error - falls
# through to the conservative uncommitted-work refusal, as does any entry that is
# not exactly a clean submodule sitting on a different pin. The diagnosis is
# buffered and only emitted once every entry qualifies, so it can never
# contradict the verdict.
#
# No remedy command is printed, deliberately. That containment check reads local
# refs only and never fetches, because this gate has to stay usable offline. A
# remote-tracking ref that has gone stale - its upstream branch deleted or
# force-pushed, and never pruned - therefore still reads as containment, so a
# commit that is really unpushed can look contained. Naming the submodule and both
# pins is what the operator actually needs; printing a checkout command on a
# judgement that can be fooled could cost them that commit, so the remedy is left
# to the operator, who can see the whole picture.
describe_stale_submodule_pins() { # <worktree> <status>
  local worktree=$1 status=$2 line path want have unpushed lines=
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case $line in ' M '*) path=${line#' M '} ;; *) return 1 ;; esac
    [ "$(git -C "$worktree" ls-files --stage -- "$path" 2>/dev/null | cut -c1-6)" = 160000 ] || return 1
    [ -z "$(git -C "$worktree/$path" status --porcelain 2>/dev/null)" ] || return 1
    want=$(git -C "$worktree" rev-parse --verify --quiet "HEAD:$path" 2>/dev/null) || return 1
    have=$(git -C "$worktree/$path" rev-parse --verify --quiet HEAD 2>/dev/null) || return 1
    [ "$want" != "$have" ] || return 1
    unpushed=$(git -C "$worktree/$path" log --format=%H --max-count=1 "$have" --not --remotes -- 2>/dev/null) || return 1
    [ -z "$unpushed" ] || return 1
    lines+="error: submodule '$path' is checked out at $have, but this base records $want"$'\n'
  done <<EOF
$status
EOF
  [ -n "$lines" ] || return 1
  printf '%s' "$lines" >&2
}

spawn_worktree_has_origin_config() { # <worktree>
  # Resolved remote.origin.* variables cover Git's effective include/includeIf chain; raw headers are also detected in the worktree config and any included file Git names through another variable. Git cannot enumerate a variable-less included file, so an empty origin section that is its only content remains indistinguishable from absence and intentionally proceeds rather than reimplementing Git's config parser.
  local worktree=$1 config origin key seen=$'\n'
  git -C "$worktree" config --get-regexp '^remote\.origin\.' >/dev/null 2>&1 && return 0
  while IFS=$'\t' read -r origin key; do
    case $origin in file:*) config=${origin#file:} ;; *) continue ;; esac
    [ -f "$config" ] || continue
    case $seen in *$'\n'"$config"$'\n'*) continue ;; esac
    seen+="$config"$'\n'
    awk '/^[[:space:]]*\[[[:space:]]*[Rr][Ee][Mm][Oo][Tt][Ee][[:space:]]+"origin"[[:space:]]*\][[:space:]]*([#;].*)?$/ || /^[[:space:]]*\[[[:space:]]*[Rr][Ee][Mm][Oo][Tt][Ee]\.origin[[:space:]]*\][[:space:]]*([#;].*)?$/ { found=1 } END { exit !found }' "$config" && return 0
  done < <(git -C "$worktree" config --list --show-origin 2>/dev/null || true)
  return 1
}

freshen_spawn_worktree_base() { # <worktree> [<base-branch>] [<lands-locally>]
  local worktree=$1 base=${2:-} lands_locally=${3:-0} default target expected actual status landed
  status=$(git -C "$worktree" -c core.quotePath=false status --porcelain) || {
    echo "error: could not inspect pooled worktree '$worktree' before refreshing its base" >&2
    return 1
  }
  if [ -n "$status" ]; then
    if describe_stale_submodule_pins "$worktree" "$status"; then
      echo "error: pooled worktree '$worktree' has a stale submodule checkout, not uncommitted work; refusing to launch and leaving it untouched" >&2
    else
      echo "error: pooled worktree '$worktree' is not clean; refusing to discard uncommitted work while refreshing its base" >&2
    fi
    return 1
  fi
  if [ "$LOCAL_BASE_SET" -eq 1 ]; then
    # Object lookup in a partial clone must also stay offline.
    local project_common slot_common GIT_ALLOW_PROTOCOL=
    export GIT_ALLOW_PROTOCOL
    project_common=$(git -C "$PROJ_ABS" rev-parse --path-format=absolute --git-common-dir) || return 1
    slot_common=$(git -C "$worktree" rev-parse --path-format=absolute --git-common-dir) || return 1
    if [[ ! "$project_common" -ef "$slot_common" ]]; then
      echo "error: pinned local launch requires a linked worktree of the spawning project" >&2
      return 1
    fi
    target="refs/heads/$BRANCH"
    if ! git -C "$PROJ_ABS" show-ref --verify --quiet "$target"; then
      default=$(default_branch "$PROJ_ABS") || return 1
      target="refs/heads/$default"
    fi
    expected=$(git -C "$PROJ_ABS" rev-parse --verify "$target^{commit}") || return 1
    if [ "$expected" != "$LOCAL_BASE_COMMIT" ] && [ "${spawn_replaying:-0}" = 1 ] &&
      [ "$target" != "refs/heads/$BRANCH" ] &&
      git -C "$PROJ_ABS" merge-base --is-ancestor "$LOCAL_BASE_COMMIT" "$expected" 2>/dev/null; then
      # A deferred new task waited while the default branch moved forward:
      # it starts from the branch it was meant to start from, not a stale tip.
      echo "note: deferred launch moves its pinned base $LOCAL_BASE_COMMIT forward to $expected"
      LOCAL_BASE_COMMIT=$expected
    fi
    if [ "$expected" != "$LOCAL_BASE_COMMIT" ]; then
      echo "error: local $target is at $expected; requested $LOCAL_BASE_COMMIT; refusing stale launch" >&2
      return 1
    fi
    # Leave every named branch in place, even when the slot was attached.
    git -C "$worktree" checkout --quiet --detach "$expected" || return 1
    actual=$(git -C "$worktree" rev-parse --verify HEAD) || return 1
    if [ "$actual" != "$expected" ] || [ "$actual" != "$(git -C "$PROJ_ABS" rev-parse --verify "$target")" ]; then
      echo "error: pinned worktree or local ref changed during launch" >&2
      return 1
    fi
    echo "verified local base $target at $expected for $ID"
    return 0
  fi
  if ! spawn_worktree_has_origin_config "$worktree"; then
    [ -z "$base" ] || {
      echo "error: pooled worktree '$worktree' has no origin, so it cannot start from base branch '$base'" >&2
      return 1
    }
    return 0
  fi
  if ! git -C "$worktree" fetch --quiet origin; then
    echo "error: could not fetch origin for pooled worktree '$worktree'; refusing to launch from a potentially stale base" >&2
    return 1
  fi
  if [ -n "$base" ]; then
    default=$base
  else
    if ! git -C "$worktree" remote set-head origin --auto >/dev/null 2>&1; then
      echo "error: could not resolve origin's current default branch for pooled worktree '$worktree'; refusing to launch from a potentially stale base" >&2
      return 1
    fi
    default=$(default_branch "$worktree") || {
      echo "error: could not determine origin's default branch for pooled worktree '$worktree'; refusing to launch from a potentially stale base" >&2
      return 1
    }
  fi
  target="origin/$default"
  if ! git -C "$worktree" fetch --quiet origin "+refs/heads/$default:refs/remotes/origin/$default"; then
    echo "error: could not fetch '$target' for pooled worktree '$worktree'; refusing to launch from a potentially stale base" >&2
    return 1
  fi
  expected=$(git -C "$worktree" rev-parse --verify --quiet "$target^{commit}" 2>/dev/null) || {
    echo "error: '$target' is not a commit for pooled worktree '$worktree'; refusing to launch from a potentially stale base" >&2
    return 1
  }
  # Local-only work lands on the local default branch (bin/fm-merge-local.sh)
  # and never reaches the remote, so that branch is the base whenever it exists.
  if [ "$lands_locally" = 1 ] && [ -z "$base" ] \
    && landed=$(git -C "$worktree" rev-parse --verify --quiet "refs/heads/$default^{commit}" 2>/dev/null); then
    git -C "$worktree" merge-base --is-ancestor "$expected" "$landed" \
      || echo "warning: local $default ($landed) does not contain origin/$default ($expected); starting from local $default, so upstream commits are not included until the operator syncs local $default with origin/$default" >&2
    target="refs/heads/$default"
    expected=$landed
  fi
  if ! git -C "$worktree" reset --hard "$target" >/dev/null; then
    echo "error: could not reset pooled worktree '$worktree' to '$target'; refusing to launch from a potentially stale base" >&2
    return 1
  fi
  actual=$(git -C "$worktree" rev-parse --verify --quiet HEAD 2>/dev/null || true)
  if [ "$actual" != "$expected" ]; then
    echo "error: pooled worktree '$worktree' is at '${actual:-unknown}', not current '$target' ('$expected'); refusing to launch" >&2
    return 1
  fi
}

spawn_verify_preserved_branch() {
  local actual_ref actual_head shared_head
  actual_ref=$(git -C "$WT" symbolic-ref -q HEAD) &&
    actual_head=$(git -C "$WT" rev-parse --verify HEAD) &&
    shared_head=$(fm_preserved_branch_tip "$PROJ_ABS" "$SAVED_BRANCH") &&
    [ "$actual_ref" = "refs/heads/$SAVED_BRANCH" ] &&
    [ "$actual_head" = "$SAVED_HEAD" ] && [ "$shared_head" = "$SAVED_HEAD" ] || {
    echo "error: $WT is not on preserved branch $SAVED_BRANCH at $SAVED_HEAD; refusing to start $ID" >&2
    return 1
  }
}

spawn_check_preserved_copy() {
  local project_common slot_common dirty current_ref
  project_common=$(git -C "$PROJ_ABS" rev-parse --path-format=absolute --git-common-dir) &&
    slot_common=$(git -C "$WT" rev-parse --path-format=absolute --git-common-dir) &&
    [[ "$project_common" -ef "$slot_common" ]] || {
    echo "error: resuming preserved branch $SAVED_BRANCH requires a linked worktree of $PROJ_ABS" >&2
    return 1
  }
  [ "$RELAUNCH" = 0 ] || return 0
  dirty=$(git -C "$WT" status --porcelain --untracked-files=all) || return 1
  current_ref=$(git -C "$WT" symbolic-ref -q HEAD) || current_ref=
  if [ -n "$dirty" ] || { [ -n "$current_ref" ] && [ "$current_ref" != "refs/heads/$SAVED_BRANCH" ]; }; then
    echo "error: $WT is dirty or holds another branch; refusing to check out preserved branch $SAVED_BRANCH" >&2
    return 1
  fi
}

spawn_bind_preserved_branch() {
  spawn_check_preserved_copy || return 1
  if [ "$RELAUNCH" = 0 ] && ! git -C "$WT" symbolic-ref -q HEAD >/dev/null; then
    if [ "$(fm_preserved_branch_tip "$PROJ_ABS" "$SAVED_BRANCH")" != "$SAVED_HEAD" ]; then
      echo "error: preserved branch $SAVED_BRANCH changed during allocation" >&2
      return 1
    fi
    git -C "$WT" switch --quiet --no-guess --no-overwrite-ignore -- "$SAVED_BRANCH" || return 1
  fi
  # A replacement worker must inherit the index and working files exactly as
  # its predecessor left them. In particular, never switch a relaunch's copy.
  spawn_verify_preserved_branch
}

herdr_projection_meta_field_exact() { # <meta> <key>
  local meta=$1 key=$2 count
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 1
  count=$(grep -c "^${key}=" "$meta" 2>/dev/null || true)
  [ "$count" = 1 ] || return 1
  grep "^${key}=" "$meta" 2>/dev/null | cut -d= -f2-
}

# A stale presentation journal never grants launch authority.
# Under the session lock, authoritative metadata must identify one positively
# dead or agent-free endpoint before token inspection may allow flat fallback.
# Exact Herdr fields are retained for the narrower version 2 reclaim path.
herdr_projection_existing_meta_allows_flat() { # <meta>
  local meta=$1 old_backend old_target old_session old_pane old_state target_session target_pane
  HERDR_RECOVERY_BACKEND=""
  HERDR_RECOVERY_WORKSPACE_ID=""
  HERDR_RECOVERY_TAB_ID=""
  HERDR_RECOVERY_PANE_ID=""
  old_backend=$(fm_backend_of_meta "$meta")
  old_target=$(fm_backend_target_of_meta "$meta")
  [ -n "$old_target" ] || {
    echo "error: existing metadata for $ID has no endpoint; refusing duplicate launch while its herdr presentation journal is quarantined" >&2
    return 1
  }
  HERDR_RECOVERY_BACKEND=$old_backend
  if [ "$old_backend" = herdr ]; then
    fm_backend_herdr_parse_target "$old_target" || {
      echo "error: existing herdr endpoint for $ID is malformed; refusing duplicate launch" >&2
      return 1
    }
    target_session=$FM_BACKEND_HERDR_SESSION
    target_pane=$FM_BACKEND_HERDR_PANE
    old_session=$(herdr_projection_meta_field_exact "$meta" herdr_session) || {
      echo "error: existing herdr metadata for $ID has an ambiguous session; refusing duplicate launch" >&2
      return 1
    }
    HERDR_RECOVERY_WORKSPACE_ID=$(herdr_projection_meta_field_exact "$meta" herdr_workspace_id) || {
      echo "error: existing herdr metadata for $ID has an ambiguous workspace; refusing duplicate launch" >&2
      return 1
    }
    HERDR_RECOVERY_TAB_ID=$(herdr_projection_meta_field_exact "$meta" herdr_tab_id) || {
      echo "error: existing herdr metadata for $ID has an ambiguous tab; refusing duplicate launch" >&2
      return 1
    }
    old_pane=$(herdr_projection_meta_field_exact "$meta" herdr_pane_id) || {
      echo "error: existing herdr metadata for $ID has an ambiguous pane; refusing duplicate launch" >&2
      return 1
    }
    [ "$target_session" = "$old_session" ] && [ "$target_pane" = "$old_pane" ] || {
      echo "error: existing herdr metadata for $ID has inconsistent endpoint identities; refusing duplicate launch" >&2
      return 1
    }
    HERDR_RECOVERY_PANE_ID=$old_pane
    fm_backend_herdr_server_ensure "$old_session" || {
      echo "error: existing herdr endpoint for $ID could not be inspected; refusing duplicate launch" >&2
      return 1
    }
    old_state=$(fm_backend_herdr_pane_agent_state "$old_session" "$old_pane")
    case "$old_state" in
    # A stale registration over a shell-only pane is agent-free for RECOVERY
    # (--relaunch reuses the pane, issue #4115), but the duplicate-launch
    # corridor keeps refusing it like every other non-husk state, so a fresh
    # spawn is refused here consistently with the reclaim and presentation
    # gates downstream.
    dead | no-agent) return 0 ;;
    live | stale-agent | unknown)
      echo "error: existing herdr endpoint for $ID is $old_state; refusing duplicate launch" >&2
      return 1
      ;;
    esac
  fi
  old_state=$(fm_backend_agent_alive "$old_backend" "$old_target")
  case "$old_state" in
  dead) return 0 ;;
  alive | unknown)
    echo "error: existing $old_backend endpoint for $ID is $old_state; refusing duplicate launch" >&2
    return 1
    ;;
  esac
}

if [ "$INSTALLATION" = 1 ] && [[ "$HARNESS" == claude* ]]; then
  fm_installation_scout_brief_valid "$DATA/$ID" ||
    { echo 'error: Claude installation audit requires a regular read-only scout brief and no host path manifest' >&2; exit 1; }
  [ "$BACKLOG_TRANSITION" != 1 ] || [ "$FM_BACKLOG_ROW_KIND" = scout ] ||
    { echo 'error: Claude installation audit requires a scout backlog item' >&2; exit 1; }
fi
if [ "$BACKLOG_TRANSITION" = 1 ]; then
  spawn_preflight_actor=$(fm_lease_actor) || exit "$FM_LEASE_REFUSE_EXIT"
  if [ "$RELAUNCH" -ne 1 ] && [ "$spawn_preflight_actor" = branch ] && fm_lease_away_relocated \
      && [ "$BACKLOG_ROW_STATE" != "queued no no" ]; then
    echo "error: spawn refused - the supervision branch under the away-posture record may dispatch only queued unblocked work (already queued, or filed by the branch from the captain's away words); task $ID has no dispatchable backlog item in this home" >&2
    exit 1
  fi
fi

if [ "$KIND" = host ] || [ "$INSTALLATION" = 1 ]; then
  if [ "$RELAUNCH" -eq 0 ]; then
    [ ! -e "$WT" ] && [ ! -L "$WT" ] || { echo 'error: host scratch already exists; refusing reuse' >&2; exit 1; }
    mkdir -m 700 "$WT" || exit 1
  fi
  fm_host_scratch_valid "$WT" || { echo 'error: unsafe host scratch directory' >&2; exit 1; }
fi

# A project whose registry entry links install=<project> gets its installation
# follow-up queued now, blocked until this task lands, before any endpoint or
# local copy exists (bin/fm-install-followup.sh owns the link's contract).
if [ "$RELAUNCH" -eq 0 ] && [ "$KIND" = ship ]; then
  FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    "$FM_ROOT/bin/fm-install-followup.sh" ensure "$ID" "$(basename "$PROJ_ABS")" >&2 || {
    echo "error: $ID cannot launch: its project links a local installation whose follow-up could not be queued (see above); fix that and spawn again" >&2
    exit 1
  }
fi

if [ "$KIND" != secondmate ]; then
  case "$HARNESS" in
    codex|claude) python3 "$FM_ROOT/bin/fm-worker-relay.py" --status "$FM_HOME" "$HARNESS" "$MODEL" || true ;;
    *) echo "worker context relay ($HARNESS): unsupported harness; supported: codex, claude" ;;
  esac
fi

if [ "$SPAWN_META_LOCK_HELD" != 1 ]; then
  SPAWN_META_LOCK=$(fm_meta_lock_path "$STATE/$ID.meta") || exit 1
  fm_lock_acquire_wait "$SPAWN_META_LOCK"
  SPAWN_META_LOCK_HELD=1
fi
if [ -e "$STATE/$ID.backlog-close" ] || [ -L "$STATE/$ID.backlog-close" ]; then
  echo "error: task $ID has a pending authoritative backlog close at $STATE/$ID.backlog-close; finish or repair that close before dispatching a new worker" >&2
  exit 1
fi

W="fm-$ID"
fm_diag_flow_step endpoint 2>/dev/null || :
if [ "$RELAUNCH" -eq 1 ]; then
  # A secondmate's home already resolved WT above through the same validation a
  # fresh secondmate spawn uses; every other kind takes the recorded worktree.
  # Either way the worktree is REUSED, never re-created: its branch, commits and
  # uncommitted changes are exactly as the previous agent left them, and nothing
  # below may touch them.
  [ "$KIND" = secondmate ] || WT=$RELAUNCH_WT
  # Every replacement route (control, context relay and parked resume) comes
  # here. Only a bound presentation records a parent to restore. An attempt
  # journal still needs the duplicate check under the same session lock.
  if [ "$BACKEND" = herdr ] && [ "$KIND" != secondmate ] &&
    spawn_herdr_relaunch_uses_projection; then
    HERDR_PROJECTED=1
    HERDR_PRESENTATION_JOURNAL="$STATE/$ID.herdr-presentation"
    spawn_herdr_relaunch_presentation_lock || {
      echo "error: herdr relaunch could not acquire its presentation lock" >&2
      exit 1
    }
    fm_backend_herdr_projection_journal_snapshot "$HERDR_PRESENTATION_JOURNAL" "$ID" || exit 1
    HERDR_HOME_ID=$(fm_backend_herdr_projection_home_identity "$FM_HOME") || exit 1
    HERDR_PARENT_LABEL=$(fm_backend_herdr_workspace_label)
    HERDR_PARENT_WORKSPACE_ID=
    # shellcheck disable=SC2153 # journal_snapshot populates the binding fields.
    if [ "$FM_BACKEND_HERDR_JOURNAL_VERSION" = 2 ]; then
      [ "$FM_BACKEND_HERDR_JOURNAL_HOME" = "$HERDR_HOME_ID" ] &&
        [ "$FM_BACKEND_HERDR_JOURNAL_SESSION" = "$HERDR_SES" ] &&
        [ "$FM_BACKEND_HERDR_JOURNAL_PARENT_LABEL" = "$HERDR_PARENT_LABEL" ] || {
        echo "error: herdr relaunch projection belongs to another home or session" >&2
        exit 1
      }
      HERDR_PARENT_WORKSPACE_ID=$FM_BACKEND_HERDR_JOURNAL_PARENT_WORKSPACE_ID
    else
      HERDR_PROJECTED=0
    fi
    if [ "$SPAWN_CONTROL_PARENT" = 1 ] && [ -n "${FM_CONTROL_HERDR_ROUTE:-}" ]; then
      # Never downgrade a verified live handoff to a new workspace if the
      # original binding changed while the old worker was exiting.
      current_route=$(fm_backend_herdr_handoff_route "$HERDR_SES" "$HERDR_PRESENTATION_JOURNAL" \
        "$ID" "$RELAUNCH_META" "$RELAUNCH_TARGET") &&
        [ "$current_route" = "$FM_CONTROL_HERDR_ROUTE" ] && [ "$RELAUNCH_REBIND" = 0 ] || {
        echo "error: Herdr handoff route for $ID changed during exit; restore the original binding before recovery" >&2
        exit 1
      }
      unset FM_CONTROL_HERDR_ROUTE
    elif [ "$FM_BACKEND_HERDR_JOURNAL_VERSION" = 1 ]; then
      # Endpoint validation already proved this task's pane agent-free or
      # absent. Keep the journal intact and let ordinary recovery below
      # adopt that pane or rebind it in the recorded session.
      fm_backend_herdr_projection_recovery_allows_flat "$HERDR_SES" \
        "$HERDR_PRESENTATION_JOURNAL" "$ID" || exit 1
    elif [ "$FM_BACKEND_HERDR_JOURNAL_WORKSPACE_ID" = "$HERDR_WORKSPACE_ID" ] &&
      [ "$FM_BACKEND_HERDR_JOURNAL_TAB_ID" = "$HERDR_TAB_ID" ] &&
      [ "$FM_BACKEND_HERDR_JOURNAL_PANE_ID" = "$HERDR_PANE_ID" ] &&
      fm_backend_herdr_projection_live_binding_matches "$HERDR_SES" \
        "$FM_BACKEND_HERDR_JOURNAL_PROJECTION_ID" "$HERDR_WORKSPACE_ID" \
        "$HERDR_TAB_ID" "$HERDR_PANE_ID" "$HERDR_PARENT_WORKSPACE_ID" \
        "$HERDR_PARENT_LABEL" "$FM_BACKEND_HERDR_JOURNAL_WORKSPACE_LABEL" "$W"; then
      : # A correctly projected endpoint survives an ordinary context handoff.
    else
      fm_backend_herdr_projection_recovery_allows_flat "$HERDR_SES" \
        "$HERDR_PRESENTATION_JOURNAL" "$ID" || exit 1
      # The parent workspace is presentation, not task identity: it vanishes
      # when its last pane closes (a sibling's cleanup), so recreate it.
      if [ -n "$HERDR_PARENT_WORKSPACE_ID" ] && [ "$(fm_backend_herdr_workspace_presence_state \
        "$HERDR_SES" "$HERDR_PARENT_WORKSPACE_ID")" = dead ]; then
        HERDR_PARENT_WORKSPACE_ID=
      fi
      if [ -z "$HERDR_PARENT_WORKSPACE_ID" ]; then
        HERDR_PARENT_WORKSPACE_ID=$(HERDR_PANE_ID="$RELAUNCH_LAUNCHER_PANE_ID" \
          fm_backend_herdr_container_ensure "$WT" launcher-home "$HERDR_SES") || exit 1
        HERDR_PARENT_WORKSPACE_ID=${HERDR_PARENT_WORKSPACE_ID%%$'\t'*}
        HERDR_PARENT_WORKSPACE_ID=${HERDR_PARENT_WORKSPACE_ID#*:}
      fi
      fm_backend_herdr_projection_parent_matches "$HERDR_SES" "$HERDR_PARENT_WORKSPACE_ID" "$HERDR_PARENT_LABEL" || {
        echo "error: herdr relaunch could not verify its original presentation parent" >&2
        exit 1
      }
      HERDR_OLD_PANE_ID=$HERDR_PANE_ID
      HERDR_PROJECTION_ID=$(fm_backend_herdr_projection_journal_create "$STATE" "$ID" restart) || exit 1
      HERDR_PROJECTION_LABEL=$(fm_backend_herdr_projection_workspace_label "$ID" "$HERDR_PROJECTION_ID")
      if ! HERDR_SESSION="$HERDR_SES" fm_backend_herdr_projection_create_task "$WT" "$HERDR_PROJECTION_LABEL" "$W"; then
        if [ "$FM_BACKEND_HERDR_PROJECTION_CLEANUP_SAFE" = 1 ]; then
          HERDR_PROJECTION_ABORT_CLEANUP=1
          HERDR_PROJECTION_ABORT_SESSION=$HERDR_SES
          HERDR_PROJECTION_ABORT_TASK_PANE=$FM_BACKEND_HERDR_PROJECTION_PANE_ID
          HERDR_PROJECTION_ABORT_SEEDED_PANE=$FM_BACKEND_HERDR_PROJECTION_SEEDED_PANE_ID
        fi
        exit 1
      fi
      HERDR_WORKSPACE_ID=$FM_BACKEND_HERDR_PROJECTION_WORKSPACE_ID
      HERDR_TAB_ID=$FM_BACKEND_HERDR_PROJECTION_TAB_ID
      HERDR_PANE_ID=$FM_BACKEND_HERDR_PROJECTION_PANE_ID
      HERDR_PROJECTION_ABORT_CLEANUP=1
      HERDR_PROJECTION_ABORT_SESSION=$HERDR_SES
      HERDR_PROJECTION_ABORT_TASK_PANE=$HERDR_PANE_ID
      HERDR_PROJECTION_ABORT_SEEDED_PANE=$FM_BACKEND_HERDR_PROJECTION_SEEDED_PANE_ID
      fm_backend_herdr_projection_order_best_effort "$HERDR_SES" "$HERDR_WORKSPACE_ID" \
        "$HERDR_PARENT_LABEL" "$HERDR_PARENT_WORKSPACE_ID"
      fm_backend_herdr_projection_journal_bind "$HERDR_PRESENTATION_JOURNAL" "$ID" \
        "$HERDR_HOME_ID" "$HERDR_SES" "$HERDR_WORKSPACE_ID" "$HERDR_TAB_ID" "$HERDR_PANE_ID" \
        "$HERDR_PARENT_WORKSPACE_ID" "$HERDR_PARENT_LABEL" "$HERDR_PROJECTION_LABEL" "$W" || exit 1
      if [ "$RELAUNCH_REBIND" -eq 0 ]; then
        fm_backend_herdr_projection_close_pane_focus_preserving \
          "$HERDR_SES" "$HERDR_OLD_PANE_ID" no-agent || exit 1
      fi
      RELAUNCH_TARGET="$HERDR_SES:$HERDR_PANE_ID"
      RELAUNCH_REBIND=0
    fi
  fi
  if [ "$RELAUNCH_REBIND" -eq 0 ]; then
    # Adopt the recorded endpoint instead of creating one. This is what keeps a
    # relaunch a REPLACEMENT rather than a second copy of the task: no new
    # terminal, no second worktree, and every uncommitted change left exactly
    # where the previous agent left it.
    T=$RELAUNCH_TARGET
    WT_TARGET=$T
    SES=${T%%:*}
  else
    # The recorded endpoint is authoritatively gone, so there is nothing to
    # adopt: create ONE fresh endpoint for the same task, opened directly in the
    # recorded worktree. The record published below writes window= (and herdr's
    # ids) from these values, which is the whole rebind - the task id, brief,
    # worktree, armed poll and status log are untouched.
    #
    # Herdr reaches here only on a PROVEN-gone pane: its every read is scoped to
    # the session the record names (fm_control_endpoint_absence_verdict owns
    # that argument). tmux and every secondmate were already refused.
    #
    # Projected replacements were restored above. This is the ordinary flat
    # container path when task presentation is disabled or unrecorded.
    #
    # The endpoint minted below is closed by the abort cleanup when this
    # attempt fails before its replacement record is published.
    #
    # Re-create the tab under the RECORDED herdr session. Without the explicit
    # session the container would resolve from the AMBIENT one
    # (${HERDR_SESSION:-default}), so reclaiming a task recorded on a named
    # session from a seat that is not in it would silently relocate the task
    # onto another herdr server - an identity change, published as a
    # self-consistent but wrong record.
    if [ "$BACKEND" = tmux ]; then
      SES=${RELAUNCH_TARGET%%:*}
      fm_backend_tmux_create_task "$SES" "$W" "$WT" >/dev/null || exit 1
      T="$SES:$W"
      SPAWN_ENDPOINT_CREATED=1
      WT_TARGET=$T
    else
    HERDR_REBIND_SES=${RELAUNCH_TARGET%%:*}
    HERDR_CONTAINER_RAW=$(HERDR_PANE_ID="$RELAUNCH_LAUNCHER_PANE_ID" \
      fm_backend_herdr_container_ensure "$PROJ_ABS" launcher-home "$HERDR_REBIND_SES") || {
      # container_ensure returns 1 for several unrelated reasons - a failed
      # version check, a server that will not start, an ambiguous workspace
      # label, a cross-session launcher identity, a failed workspace create -
      # and each already printed its own accurate message. Add only what this
      # layer actually knows, and name the session mismatch solely when there
      # IS one, rather than asserting a cause this condition cannot establish.
      #
      # A seat with NO herdr pane never reaches the cross-session guard at all:
      # fm_backend_herdr_launcher_identity returns 2 for it and the placement
      # falls back to the recorded session's labeled container, which is what
      # makes a plain ssh or cron reclaim work. Its ambient session still reads
      # `default` (fm_backend_herdr_session's fallback), so the inequality alone
      # would fire for EVERY named-session task reclaimed from a plain shell and
      # send the operator chasing a session mismatch that was never the cause.
      HERDR_AMBIENT_SES=$(fm_backend_herdr_session)
      if [ -n "$RELAUNCH_LAUNCHER_PANE_ID" ] && [ "$HERDR_AMBIENT_SES" != "$HERDR_REBIND_SES" ]; then
        echo "error: task $ID's endpoint could not be re-created in its recorded herdr session '$HERDR_REBIND_SES'; this seat is running in herdr session '$HERDR_AMBIENT_SES', and a reclaim never moves a task to another session" >&2
      else
        echo "error: task $ID's endpoint could not be re-created in its recorded herdr session '$HERDR_REBIND_SES'; see the refusal above for what failed" >&2
      fi
      exit 1
    }
    CONTAINER=${HERDR_CONTAINER_RAW%%$'\t'*}
    HERDR_SEEDED_DEFAULT_TAB_ID=${HERDR_CONTAINER_RAW#*$'\t'}
    HERDR_SES=${CONTAINER%%:*}
    HERDR_WORKSPACE_ID=${CONTAINER#*:}
    HERDR_TASK_IDS=$(fm_backend_herdr_create_task "$CONTAINER" "$W" "$WT" "$HERDR_SEEDED_DEFAULT_TAB_ID") || exit 1
    read -r HERDR_TAB_ID HERDR_PANE_ID <<EOF
$HERDR_TASK_IDS
EOF
    if [ -z "$HERDR_TAB_ID" ] || [ -z "$HERDR_PANE_ID" ]; then
      echo "error: herdr did not return a tab/pane id for $W" >&2
      exit 1
    fi
    T="$HERDR_SES:$HERDR_PANE_ID"
    SPAWN_ENDPOINT_CREATED=1
    SES=$HERDR_SES
    WT_TARGET=$T
    fi
  fi
else
  case "$BACKEND" in
  tmux)
    SES=$(fm_backend_tmux_container_ensure)
    T="$SES:$W"
    # #134 robustness (tmux): fm_backend_tmux_create_task captures a stable window
    # id and pins the window name (automatic-rename/allow-rename off) so a captain's
    # non-default tmux config cannot rename the window away from fm-<id> once
    # treehouse cd's into the worktree. WT_TARGET carries that stable id for the
    # rename-critical worktree-detection steps below; the persisted window= handle
    # stays $T (the name form), which is safe now that rename is disabled.
    WID=$(fm_backend_tmux_create_task "$SES" "$W" "$PROJ_ABS") || exit 1
    SPAWN_ENDPOINT_CREATED=1
    WT_TARGET="$WID"
    ;;
  herdr)
    # fm_backend_herdr_workspace_label resolves the target workspace from
    # FM_HOME. For every KIND except secondmate, this process's own FM_HOME is
    # already the right home (the primary spawning its own crewmate/scout, or
    # a secondmate spawning ITS OWN crewmate/scout from its own process's
    # FM_HOME - the latter needs no glue at all). A --secondmate spawn is the
    # one case that does: it is the PRIMARY's own fm-spawn.sh process
    # launching a DIFFERENT home (PROJ_ABS, already validated above as the
    # secondmate's home), so FM_HOME here still names the primary. Shadow it
    # to PROJ_ABS for just these two calls (bash restores it automatically
    # after each prefixed simple-command call) so the secondmate's tab lands
    # in the secondmate's own workspace, not the primary's "firstmate" one.
    #
    # Placement, separately from labeling: a crewmate/scout belongs in the
    # EXACT herdr workspace this launching process is itself running in, which
    # only its own herdr pane identity can name (a same-labeled sibling
    # workspace must never be adopted). A --secondmate launch is the exception -
    # it stands up a DIFFERENT home's own workspace by design - so it asks for
    # the per-home container instead of inheriting this launcher's.
    HERDR_LABEL_HOME=$FM_HOME
    HERDR_LAUNCHER_RELATIONSHIP='launcher-home'
    if [ "$KIND" = secondmate ]; then
      HERDR_LABEL_HOME=$PROJ_ABS
      HERDR_LAUNCHER_RELATIONSHIP='other-home'
    fi
    HERDR_PRESENTATION_JOURNAL=$(fm_backend_herdr_projection_journal_path "$STATE" "$ID")
    HERDR_PROJECTED=0
    HERDR_FRESH_PROJECTION=0
    # Why a task lands as a tab of the launcher's workspace, kept in its meta.
    HERDR_FLAT_REASON=
    if [ "$KIND" != secondmate ] && ! fm_backend_herdr_presentation_enabled "$CONFIG" "$STATE"; then
      # A home configured off is flat by choice; only a fallback names a reason.
      [ "${FM_BACKEND_HERDR_PRESENTATION_PREFERENCE:-}" = off ] ||
        HERDR_FLAT_REASON="release floor not verified (${FM_BACKEND_HERDR_PRESENTATION_RELEASE:-unknown})"
    elif [ "$KIND" != secondmate ]; then
      HERDR_SES=$(fm_backend_herdr_session)
      HERDR_PARENT_LABEL=$(FM_HOME="$HERDR_LABEL_HOME" fm_backend_herdr_workspace_label)
      if [ -e "$HERDR_PRESENTATION_JOURNAL" ] || [ -L "$HERDR_PRESENTATION_JOURNAL" ]; then
        fm_backend_herdr_server_ensure "$HERDR_SES" || {
          echo "error: herdr presentation recovery could not ensure its exact named session" >&2
          exit 1
        }
        # Refuse-by-default on contention. Wait only when the caller opted in
        # with --herdr-resume-lock-wait (see header).
        if [ "$HERDR_RESUME_LOCK_WAIT" = 1 ]; then
          spawn_herdr_presentation_order_lock_acquire "$HERDR_SES" wait || {
            echo "error: herdr presentation recovery could not resolve its session lock" >&2
            exit 1
          }
        else
          spawn_herdr_presentation_order_lock_acquire "$HERDR_SES" || {
            if [ "$spawn_replaying" = 1 ] && [ "${HERDR_PRESENTATION_LOCK_BUSY:-0}" = 1 ]; then
              # The exact request is already durable. Keep the journal and
              # endpoint untouched and retry after the live lock owner exits.
              reason="Herdr presentation lock busy for $ID. Retry the saved launch when the session is available."
              spawn_defer_marker "$reason" null capacity herdr-presentation || exit 1
              fm_diag_flow_end "$FM_PROJECT_CAPACITY_DEFER_EXIT" session-busy 2>/dev/null || :
              exit "$FM_PROJECT_CAPACITY_DEFER_EXIT"
            fi
            echo "error: herdr presentation recovery could not acquire its session lock; refusing a concurrent resume" >&2
            exit 1
          }
        fi
        if [ -e "$STATE/$ID.meta" ] || [ -L "$STATE/$ID.meta" ]; then
          herdr_projection_existing_meta_allows_flat "$STATE/$ID.meta" || exit 1
        fi
        fm_backend_herdr_projection_recovery_allows_flat \
          "$HERDR_SES" "$HERDR_PRESENTATION_JOURNAL" "$ID" || exit 1
        if [ "${HERDR_RECOVERY_BACKEND:-}" = herdr ]; then
          set +e
          FM_HOME="$HERDR_LABEL_HOME" fm_backend_herdr_projection_reclaim_task \
            "$HERDR_SES" "$HERDR_PRESENTATION_JOURNAL" "$ID" "$HERDR_LABEL_HOME" \
            "$HERDR_RECOVERY_WORKSPACE_ID" "$HERDR_RECOVERY_TAB_ID" "$HERDR_RECOVERY_PANE_ID" \
            "$HERDR_PARENT_LABEL" "$W" "$PROJ_ABS"
          HERDR_RECLAIM_STATUS=$?
          set -e
          case "$HERDR_RECLAIM_STATUS" in
          0)
            HERDR_PROJECTED=1
            HERDR_WORKSPACE_ID=$HERDR_RECOVERY_WORKSPACE_ID
            HERDR_SEEDED_DEFAULT_TAB_ID=""
            HERDR_TAB_ID=$FM_BACKEND_HERDR_PROJECTION_TAB_ID
            HERDR_PANE_ID=$FM_BACKEND_HERDR_PROJECTION_PANE_ID
            HERDR_PROJECTION_ABORT_CLEANUP=1
            HERDR_PROJECTION_ABORT_SESSION=$HERDR_SES
            HERDR_PROJECTION_ABORT_TASK_PANE=$HERDR_PANE_ID
            HERDR_PROJECTION_ABORT_SEEDED_PANE=""
            ;;
          2)
            spawn_herdr_presentation_order_lock_release
            ;;
          *) exit 1 ;;
          esac
        else
          spawn_herdr_presentation_order_lock_release
          # A new launch of a task whose earlier one ended keeps only that
          # launch's journal. With no duplicate agent proven above, retire it
          # and give this launch its own space instead of the launcher's.
          if [ ! -e "$STATE/$ID.meta" ] && [ ! -L "$STATE/$ID.meta" ] && mkdir -p "$DATA/$ID" &&
            mv -f -- "$HERDR_PRESENTATION_JOURNAL" "$DATA/$ID/herdr-presentation.superseded.$(date +%s)"; then
            HERDR_FRESH_PROJECTION=1
          else
            HERDR_FLAT_REASON="an earlier presentation journal could not be reclaimed or retired"
          fi
        fi
      elif [ ! -e "$STATE/$ID.meta" ] && [ ! -L "$STATE/$ID.meta" ]; then
        HERDR_FRESH_PROJECTION=1
      fi
      if [ "$HERDR_FRESH_PROJECTION" = 1 ]; then
        # Session lock path resolution and exact parent binding both need a
        # live named-session socket before journal publication.
        if ! fm_backend_herdr_server_ensure "$HERDR_SES"; then
          echo "warning: herdr presentation could not ensure its session server; using the ordinary flat layout without projection" >&2
          HERDR_FLAT_REASON="session server unavailable"
        elif [ "${FM_BACKEND_HERDR_PRESENTATION_PREFERENCE:-default}" = default ] &&
          ! fm_backend_herdr_presentation_default_supported "$STATE" "$HERDR_SES"; then
          HERDR_FLAT_REASON="release floor not verified (${FM_BACKEND_HERDR_PRESENTATION_RELEASE:-unknown})"
        elif spawn_herdr_presentation_order_lock_acquire "$HERDR_SES"; then
          # The projected child is placed and bound UNDER this launcher's exact
          # parent workspace. Its own herdr pane identity names that workspace
          # directly; the label lookup is only the fallback for a launcher with
          # no herdr ancestry at all. A claimed-but-broken identity refuses here
          # rather than projecting under a guessed parent.
          set +e
          fm_backend_herdr_launcher_identity "$HERDR_SES"
          HERDR_LAUNCHER_STATUS=$?
          set -e
          case "$HERDR_LAUNCHER_STATUS" in
          0) HERDR_PARENT_WORKSPACE_ID=$FM_BACKEND_HERDR_LAUNCHER_WORKSPACE_ID ;;
          2) HERDR_PARENT_WORKSPACE_ID=$(fm_backend_herdr_projection_parent_workspace_exact \
            "$HERDR_SES" "$HERDR_PARENT_LABEL" 2>/dev/null || true) ;;
          *)
            spawn_herdr_presentation_order_lock_release
            exit 1
            ;;
          esac
          if [ -z "$HERDR_PARENT_WORKSPACE_ID" ]; then
            echo "warning: herdr presentation parent is absent or ambiguous; using the ordinary flat layout without projection" >&2
            HERDR_FLAT_REASON="parent workspace absent or ambiguous"
            spawn_herdr_presentation_order_lock_release
          else
            HERDR_PROJECTION_ID=$(fm_backend_herdr_projection_journal_create "$STATE" "$ID") || exit 1
            HERDR_PROJECTION_LABEL=$(fm_backend_herdr_projection_workspace_label "$ID" "$HERDR_PROJECTION_ID")
            if ! FM_HOME="$HERDR_LABEL_HOME" fm_backend_herdr_projection_create_task \
              "$PROJ_ABS" "$HERDR_PROJECTION_LABEL" "$W"; then
              if [ "${FM_BACKEND_HERDR_PROJECTION_CLEANUP_SAFE:-0}" = 1 ]; then
                HERDR_PROJECTION_ABORT_CLEANUP=1
                HERDR_PROJECTION_ABORT_SESSION=$FM_BACKEND_HERDR_PROJECTION_SESSION
                HERDR_PROJECTION_ABORT_TASK_PANE=$FM_BACKEND_HERDR_PROJECTION_PANE_ID
                HERDR_PROJECTION_ABORT_SEEDED_PANE=$FM_BACKEND_HERDR_PROJECTION_SEEDED_PANE_ID
              fi
              exit 1
            fi
            HERDR_PROJECTED=1
            HERDR_SES=$FM_BACKEND_HERDR_PROJECTION_SESSION
            HERDR_WORKSPACE_ID=$FM_BACKEND_HERDR_PROJECTION_WORKSPACE_ID
            HERDR_SEEDED_DEFAULT_TAB_ID=$FM_BACKEND_HERDR_PROJECTION_SEEDED_TAB_ID
            HERDR_TAB_ID=$FM_BACKEND_HERDR_PROJECTION_TAB_ID
            HERDR_PANE_ID=$FM_BACKEND_HERDR_PROJECTION_PANE_ID
            HERDR_PROJECTION_ABORT_CLEANUP=1
            HERDR_PROJECTION_ABORT_SESSION=$HERDR_SES
            HERDR_PROJECTION_ABORT_TASK_PANE=$HERDR_PANE_ID
            HERDR_PROJECTION_ABORT_SEEDED_PANE=$FM_BACKEND_HERDR_PROJECTION_SEEDED_PANE_ID
            # Opt-in project groups (docs/herdr-backend.md "Project groups"):
            # an empty key keeps the block-end placement. Off costs one file test.
            HERDR_GROUP_ORDER_KEY=
            [ ! -e "$CONFIG/herdr-project-groups" ] || HERDR_GROUP_ORDER_KEY=$(FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG \
              "$SCRIPT_DIR/fm-herdr-groups.sh" order-key "$ID" "$PROJ_ABS" 2>/dev/null) || HERDR_GROUP_ORDER_KEY=
            fm_backend_herdr_projection_order_best_effort \
              "$HERDR_SES" "$HERDR_WORKSPACE_ID" "$HERDR_PARENT_LABEL" "$HERDR_PARENT_WORKSPACE_ID" "$HERDR_GROUP_ORDER_KEY"
            HERDR_HOME_ID=$(fm_backend_herdr_projection_home_identity "$HERDR_LABEL_HOME" 2>/dev/null || true)
            if [ -n "$HERDR_HOME_ID" ] &&
              fm_backend_herdr_projection_live_binding_matches \
                "$HERDR_SES" "$HERDR_PROJECTION_ID" "$HERDR_WORKSPACE_ID" \
                "$HERDR_TAB_ID" "$HERDR_PANE_ID" "$HERDR_PARENT_WORKSPACE_ID" \
                "$HERDR_PARENT_LABEL" "$HERDR_PROJECTION_LABEL" "$W" &&
              fm_backend_herdr_projection_journal_bind \
                "$HERDR_PRESENTATION_JOURNAL" "$ID" "$HERDR_HOME_ID" "$HERDR_SES" \
                "$HERDR_WORKSPACE_ID" "$HERDR_TAB_ID" "$HERDR_PANE_ID" \
                "$HERDR_PARENT_WORKSPACE_ID" "$HERDR_PARENT_LABEL" "$HERDR_PROJECTION_LABEL" "$W"; then
              :
            else
              echo "warning: herdr presentation could not publish an exact restart binding; this task will use flat fallback after a restart" >&2
            fi
          fi
        else
          echo "warning: herdr presentation focus lock unavailable; using the ordinary flat layout without projection" >&2
          HERDR_FLAT_REASON="presentation lock held by another launch"
        fi
      fi
    fi
    if [ "$HERDR_PROJECTED" -ne 1 ]; then
      HERDR_CONTAINER_RAW=$(FM_HOME="$HERDR_LABEL_HOME" fm_backend_herdr_container_ensure "$PROJ_ABS" "$HERDR_LAUNCHER_RELATIONSHIP") || exit 1
      # fm_backend_herdr_container_ensure echoes "<session>:<workspace_id>\t<seeded_default_tab_id>"
      # (the second field empty when this call ADOPTED a pre-existing workspace
      # rather than creating a fresh one). Split on the guaranteed single tab
      # character; the seeded tab id is threaded through to create_task
      # untouched, which is the only function permitted to prune it (never
      # re-derived from labels - see docs/herdr-backend.md "Default-tab prune").
      CONTAINER=${HERDR_CONTAINER_RAW%%$'\t'*}
      HERDR_SEEDED_DEFAULT_TAB_ID=${HERDR_CONTAINER_RAW#*$'\t'}
      HERDR_SES=${CONTAINER%%:*}
      HERDR_WORKSPACE_ID=${CONTAINER#*:}
      HERDR_TASK_IDS=$(FM_HOME="$HERDR_LABEL_HOME" fm_backend_herdr_create_task "$CONTAINER" "$W" "$PROJ_ABS" "$HERDR_SEEDED_DEFAULT_TAB_ID") || exit 1
      read -r HERDR_TAB_ID HERDR_PANE_ID <<EOF
$HERDR_TASK_IDS
EOF
    fi
    if [ -z "$HERDR_TAB_ID" ] || [ -z "$HERDR_PANE_ID" ]; then
      echo "error: herdr did not return a tab/pane id for $W" >&2
      exit 1
    fi
    T="$HERDR_SES:$HERDR_PANE_ID"
    # A projected pane already has its exact abort cleanup above.
    [ "$HERDR_PROJECTED" -eq 1 ] || SPAWN_ENDPOINT_CREATED=1
    ;;
  esac
fi
if [ "$KIND" = secondmate ]; then
  FM_INHERITABLE_CONFIG=trace-context \
    propagate_inheritable_config "$CONFIG" "$PROJ_ABS/config" ||
    echo "warning: secondmate $ID trace-context inheritance failed for $PROJ_ABS" >&2
fi
# #134 robustness: only tmux needs a worktree-detection target distinct from $T -
# its rename-safe stable window id, set as WT_TARGET=$WID in the tmux branch above.
# Every other backend addresses its pane/surface by the id already in $T, so default
# WT_TARGET to $T for them (and for any future backend) - the shared treehouse-get +
# worktree-detection steps below must never reference an unbound WT_TARGET under set -u.
: "${WT_TARGET:=$T}"
spawn_send_text_line() { # <target> <text>
  case "$BACKEND" in
  tmux) fm_backend_tmux_send_text_line "$1" "$2" ;;
  herdr) fm_backend_herdr_send_text_line "$1" "$2" ;;
  esac
}
spawn_current_path() { # <target>
  case "$BACKEND" in
  tmux) fm_backend_tmux_current_path "$1" ;;
  herdr) fm_backend_herdr_current_path "$1" ;;
  esac
}
# Treehouse stays in the foreground group while Git prepares the copy. Its
# presence extends acquisition, but never substitutes for the isolation check.
spawn_treehouse_running() { # <target>
  local names name
  case "$BACKEND" in
  tmux) names=$(fm_backend_tmux_foreground_comms "$1") ;;
  herdr)
    fm_backend_herdr_parse_target "$1" || return 1
    names=$(fm_backend_herdr_cli "$FM_BACKEND_HERDR_SESSION" pane process-info --pane "$FM_BACKEND_HERDR_PANE" 2>/dev/null \
      | jq -r '.result.process_info.foreground_processes[]?.name // empty' 2>/dev/null) || return 1
    ;;
  esac
  while IFS= read -r name; do
    [ "${name##*/}" != treehouse ] || return 0
  done <<< "$names"
  return 1
}
spawn_send_literal() { # <target> <text>
  case "$BACKEND" in
  tmux) fm_backend_tmux_send_literal "$1" "$2" ;;
  herdr) fm_backend_herdr_send_literal "$1" "$2" ;;
  esac
}
spawn_send_key() { # <target> <key>
  case "$BACKEND" in
  tmux) fm_backend_tmux_send_key "$1" "$2" ;;
  herdr) fm_backend_herdr_send_key "$1" "$2" ;;
  esac
}

# Enter the exact copy recorded for this task immediately before trust setup and
# launch. Herdr restores a pane's shell cwd from its durable tab layout, so a
# treehouse subshell's foreground cwd is not enough to keep a later pane restart
# out of the primary checkout. The same explicit cd gives every backend one
# launch boundary and makes a dropped or ignored cwd change a refusal.
spawn_enter_recorded_worktree() {
  [ "$KIND" = secondmate ] && return 0
  spawn_send_text_line "$WT_TARGET" "cd -- $(shell_quote "$WT")" || {
    echo "error: task $ID's endpoint could not be moved into its recorded worktree '$WT'; refusing to launch outside the copy holding its work" >&2
    exit 1
  }
}

# Verify the endpoint's cwd after the explicit handoff but before any harness starts.
spawn_assert_agent_worktree() {
  local expected seen i
  [ "$KIND" = secondmate ] && return 0
  expected=$(real_path_or_raw "$WT")
  for i in $(seq 1 20); do
    seen=$(spawn_current_path "$WT_TARGET" || true)
    if [ -n "$seen" ] && [ "$(real_path_or_raw "$seen")" = "$expected" ]; then
      return 0
    fi
    [ "$i" -ge 20 ] || sleep 0.5
  done
  echo "error: task $ID's worker started in '${seen:-unknown}', not its recorded worktree '$WT'; refusing to continue outside the copy holding its work" >&2
  exit 1
}

# A post-launch gate failure closes the recorded endpoint.
spawn_endpoint_cleanup() {
  fm_backend_kill "$BACKEND" "$T" "" "fm-$ID" 2>/dev/null && SPAWN_ENDPOINT_CLOSED=1 || true
}

spawn_treehouse_get() { # <attempt>, sets WT and treehouse_output
  fm_diag_flow_step checkout 2>/dev/null || :
  local treehouse_marker="FM_TREEHOUSE_RESULT_${$}${1}:" treehouse_get='treehouse get'
  local candidate='' last_seen='' last_reason='the pane reported no path'
  local previous_candidate p p_real treehouse_result waited=0
  local limit=${FM_SPAWN_TREEHOUSE_WAIT_SECONDS:-600} began=$SECONDS reported=$SECONDS
  if ! [[ $limit =~ ^[1-9][0-9]{0,8}$ ]]; then
    echo 'error: FM_SPAWN_TREEHOUSE_WAIT_SECONDS must be a positive integer of at most nine digits' >&2
    return 1
  fi
  if [ "$LOCAL_BASE_SET" -eq 1 ] || [ -n "$SAVED_BRANCH" ]; then
    treehouse_get='treehouse get --no-fetch'
  fi
  spawn_send_text_line "$WT_TARGET" "$treehouse_get; printf '\\n%s%s\\n' '$treehouse_marker' \"\$?\"" || return 1
  if [ "$SPAWN_TREEHOUSE_PROJECT_LOCK_HELD" = 1 ]; then
    SPAWN_TREEHOUSE_PROJECT_LOCK_HELD=0
    fm_lock_release "$SPAWN_TREEHOUSE_PROJECT_LOCK"
  fi

  # The pane's cwd reports Treehouse's process cwd while it is preparing a
  # worktree. Only two reads of the same isolated path prove the handoff.
  # A running Treehouse foreground can legitimately outlast the first minute.
  while :; do
    treehouse_output=$(fm_backend_capture "$BACKEND" "$WT_TARGET" 200 2>/dev/null || true)
    # A live acquisition normally has no result line. Avoid a pipeline per
    # poll, including when the terminal echoes the command containing the marker.
    treehouse_result=''
    case $'\n'${treehouse_output//$'\r'/} in
      *$'\n'"$treehouse_marker"[0-9]*)
        treehouse_result=$(printf '%s\n' "$treehouse_output" | tr -d '\r' | sed -n "s/^${treehouse_marker}\\([0-9][0-9]*\\)$/\\1/p" | tail -n 1) ;;
    esac
    if [ -n "$treehouse_result" ]; then
      treehouse_output=$(awk -v current="$treehouse_marker" '
        index($0, current) == 1 { print block $0; exit }
        /^FM_TREEHOUSE_RESULT_[0-9]+:/ { block = ""; next }
        { block = block $0 "\n" }
      ' <<< "$treehouse_output")
      if spawn_treehouse_pool_full "$treehouse_output"; then
        printf 'Treehouse get finished with status %s; output follows:\n%s\n' "$treehouse_result" "$treehouse_output" >&2
        return "$FM_PROJECT_CAPACITY_DEFER_EXIT"
      fi
      printf 'error: treehouse get finished with status %s; output follows:\n%s\n' "$treehouse_result" "$treehouse_output" >&2
      return 1
    fi
    previous_candidate=$candidate
    p=$(spawn_current_path "$WT_TARGET" || true)
    [ -z "$p" ] || last_seen="$p"
    if [ -n "$p" ] && spawn_worktree_isolated "$p"; then
      p_real=$(real_path_or_raw "$p")
      last_reason="it is an isolated worktree, but no second read agreed with it"
      if [ -n "$candidate" ] && [ "$p_real" = "$candidate" ]; then
        WT="$p"
        return 0
      fi
      candidate="$p_real"
    else
      candidate=""
      [ -z "$p" ] || last_reason=$SPAWN_WT_REASON
    fi
    waited=$((waited + 1))
    if [ $((SECONDS - began)) -ge "$limit" ]; then
      # shellcheck disable=SC2034 # Consumed by the exit diagnostic.
      _FM_FLOW_REASON=checkout-timeout
      echo "error: task $ID reached the ${limit}s Treehouse wait limit after $waited polls ($last_reason). No worker launched. Check the pool before retrying." >&2
      return 1
    fi
    if [ "$waited" -ge 60 ] && ! spawn_treehouse_running "$WT_TARGET"; then
      # The subshell can take the foreground just as its isolated cwd first
      # appears. Give that new candidate its existing second-read check.
      if [ -z "$candidate" ] || [ -n "$previous_candidate" ]; then
        break
      fi
    fi
    if [ $((waited % 15)) -eq 0 ] || [ $((SECONDS - reported)) -ge 30 ]; then
      reported=$SECONDS
      echo "task $ID: waiting for Treehouse to enter the isolated worktree ($waited polls), $((reported - began))s of ${limit}s. $(spawn_endpoint_hint)" >&2
    fi
    sleep 1
  done
  echo "error: treehouse get did not enter an isolated worktree after $waited polls and no foreground Treehouse was observed (last seen '${last_seen:-none}': $last_reason; spawning project '$PROJ_ABS'); $(spawn_endpoint_hint)" >&2
  return 1
}

if [ "$RELAUNCH" -eq 1 ]; then
  # No worktree is acquired: the recorded one is reused as-is. What must be
  # proven instead is that the adopted endpoint's shell is actually sitting in
  # that worktree, so the replacement agent starts where the work is rather
  # than wherever the pane happened to drift.
  relaunch_wt_real=$(real_path_or_raw "$WT")
  relaunch_seen=
  for _ in $(seq 1 10); do
    relaunch_seen=$(spawn_current_path "$WT_TARGET" || true)
    [ -z "$relaunch_seen" ] || [ "$(real_path_or_raw "$relaunch_seen")" != "$relaunch_wt_real" ] || break
    sleep 0.5
  done
  if [ -z "$relaunch_seen" ] || [ "$(real_path_or_raw "$relaunch_seen")" != "$relaunch_wt_real" ]; then
    if [ "$BACKEND" != herdr ]; then
      echo "error: task $ID's endpoint is in '${relaunch_seen:-unknown}', not its recorded worktree '$WT'; refusing to relaunch an agent outside the copy holding its work" >&2
      exit 1
    fi
    relaunch_cd_path=${WT//\'/\'\\\'\'}
    spawn_send_text_line "$WT_TARGET" "cd -- '$relaunch_cd_path'" || {
      echo "error: task $ID's endpoint is in '${relaunch_seen:-unknown}' and could not be told to return to its recorded worktree '$WT'; refusing to relaunch an agent outside the copy holding its work" >&2
      exit 1
    }
    for _ in $(seq 1 10); do
      relaunch_seen=$(spawn_current_path "$WT_TARGET" || true)
      [ -z "$relaunch_seen" ] || [ "$(real_path_or_raw "$relaunch_seen")" != "$relaunch_wt_real" ] || break
      sleep 0.5
    done
    if [ -z "$relaunch_seen" ] || [ "$(real_path_or_raw "$relaunch_seen")" != "$relaunch_wt_real" ]; then
      echo "error: task $ID's endpoint is in '${relaunch_seen:-unknown}' and did not return to its recorded worktree '$WT' when told to; refusing to relaunch an agent outside the copy holding its work" >&2
      exit 1
    fi
  fi
  [ "$KIND" = secondmate ] || validate_spawn_worktree "relaunch" "$T"
elif [ "$KIND" != secondmate ] && [ "$KIND" != host ] && [ "$INSTALLATION" != 1 ]; then
  treehouse_rc=0
  spawn_treehouse_get 0 || treehouse_rc=$?
  if [ "$treehouse_rc" -eq "$FM_PROJECT_CAPACITY_DEFER_EXIT" ]; then
    treehouse_wait_cause='has no eligible archive'
    fm_diag_flow_step reclaim 2>/dev/null || :
    if FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
      bash "$SCRIPT_DIR/fm-worktree-archive.sh" reclaim "$PROJ_ABS" "$ID" >&2; then
      treehouse_wait_cause='is still full after releasing its oldest eligible copy'
      treehouse_rc=0
      spawn_treehouse_get 1 || treehouse_rc=$?
    fi
    [ "$treehouse_rc" -ne "$FM_PROJECT_CAPACITY_DEFER_EXIT" ] ||
      spawn_treehouse_defer "$treehouse_output" "$treehouse_wait_cause"
  fi
  [ "$treehouse_rc" -eq 0 ] || exit "$treehouse_rc"

  if ! fm_lock_try_acquire "$SPAWN_TREEHOUSE_PROJECT_LOCK"; then
    if [ "${FM_AUTODISPATCH:-0}" = 1 ] && { [ -d "$SPAWN_TREEHOUSE_PROJECT_LOCK" ] || [ -n "${FM_LOCK_HELD_PID:-}" ]; }; then
      printf '%s\n' "$SPAWN_TREEHOUSE_PROJECT_LOCK" > "$STATE/.autodispatch-lock-$ID" || exit 1
      if [ "${FM_SPAWN_DEFERRED_RETRY:-0}" = 1 ]; then
        echo "deferred: another Treehouse slot allocation or return is in progress for $ID" >&2
      fi
      exit 76
    fi
    echo "error: another Treehouse slot allocation or return is in progress; cannot safely claim $WT" >&2
    exit 1
  fi
  SPAWN_TREEHOUSE_PROJECT_LOCK_HELD=1
  if [ -n "$SPAWN_PROJECT_CAPACITY" ]; then
    if ! fm_project_capacity_occupants "$SPAWN_TREEHOUSE_PROJECT_LOCK" "$PROJ_ABS" "$STATE" "$ID"; then
      spawn_project_capacity_unavailable 'cannot recheck project capacity after Treehouse acquisition'
    fi
    if [ "$FM_PROJECT_CAPACITY_OCCUPANTS" -ge "$SPAWN_PROJECT_CAPACITY" ]; then
      spawn_defer_marker "project $(basename "$PROJ_ABS") admits $SPAWN_PROJECT_CAPACITY worker(s) at once on this machine and $FM_PROJECT_CAPACITY_OCCUPANTS already hold a place" "$SPAWN_PROJECT_CAPACITY" || exit 1
      echo "deferred: project capacity was filled during Treehouse acquisition; task $ID was not launched and its backlog item stays queued" >&2
      exit "$FM_PROJECT_CAPACITY_DEFER_EXIT"
    fi
  fi
  validate_spawn_worktree "treehouse get" "$T"
  [ -z "$SAVED_BRANCH" ] || spawn_check_preserved_copy || exit 1

  # The claim protects old reassigned records; the durable lease prevents this
  # new task's copy from being handed out after its worker stops. Both are
  # written under the project lock before metadata publication.
  if fm_treehouse_pool_slot "$PROJ_ABS" "$WT"; then
    fm_treehouse_slot_owner_state "$WT" ''
    if [ "$FM_TREEHOUSE_SLOT_OWNER" = other ]; then
      SPAWN_TREEHOUSE_REFUSAL="error: Firstmate owner $FM_TREEHOUSE_SLOT_OWNER_ID still claims the slot yielded by Treehouse: $WT; reconcile that task's copy before dispatching into it"
      exit 1
    fi
    if [ "$FM_TREEHOUSE_SLOT_OWNER" != absent ] || ! fm_treehouse_slot_owner_claim "$WT" "$ID" "$FM_HOME"; then
      SPAWN_TREEHOUSE_REFUSAL="error: could not claim Treehouse pool slot $WT for task $ID; refusing to launch a worker whose slot cannot later be proved to be its own; $(spawn_endpoint_hint)"
      exit 1
    fi
    SPAWN_SLOT_CLAIMED=1
    reserve_rc=0
    fm_treehouse_reserve_slot "$PROJ_ABS" "$WT" "$ID" || reserve_rc=$?
    [ "$FM_TREEHOUSE_CREATED_LEASE" != 1 ] || SPAWN_SLOT_LEASED=1
    [ "$reserve_rc" = 0 ] || {
      echo "error: could not reserve Treehouse slot $WT for task $ID" >&2
      exit 1
    }
  fi
fi
if [ -n "$SAVED_BRANCH" ]; then
  spawn_bind_preserved_branch || exit 1
elif [ "$RELAUNCH" -eq 0 ] && [ "$KIND" != secondmate ] && [ "$KIND" != host ] && [ "$INSTALLATION" != 1 ]; then
  LANDS_LOCALLY=0
  if [ "$KIND" = ship ]; then
    [ "$MODE" != local-only ] || LANDS_LOCALLY=1
  elif [ "$("$FM_ROOT/bin/fm-project-mode.sh" "$(basename "$PROJ_ABS")" 2>/dev/null | cut -d' ' -f1)" = local-only ]; then
    LANDS_LOCALLY=1
  fi
  freshen_spawn_worktree_base "$WT" "$BASE_BRANCH" "$LANDS_LOCALLY" || exit 1
fi

# Re-assert the durable task copy after either treehouse acquisition or endpoint
# adoption. This also updates Herdr's restored pane shell before any harness is
# started, so a later host restart inherits the task worktree rather than the
# tab's original project directory.
spawn_enter_recorded_worktree
spawn_assert_agent_worktree

if [ "$KIND" = secondmate ] && [ -x "$WT/bin/fm-primary-effort.sh" ]; then
  FM_CONFIG_OVERRIDE="$WT/config" "$WT/bin/fm-primary-effort.sh" "$WT" "$WT" --settings-only || exit 1
fi

if [ "$KIND" != host ] && [ "$INSTALLATION" != 1 ]; then
  "$FM_ROOT/bin/fm-git-identity.sh" "$WT" "$PROJ_ABS" "$FM_HOME" || exit 1
fi

# Pre-register Claude's workspace trust for the directory this launch starts in,
# at the first point that directory is known and before any per-task state is
# created below. The dialog gates the pane before the brief is ever read, and it
# also gates loading the project settings written further down, so nothing armed
# below takes effect without it. EVERY claude launch needs it, a secondmate's
# included: its home is just as unseen by Claude as a fresh worktree, and
# skipping the step for that kind left a standalone-clone secondmate home with
# nothing registered and a pane wedged on a dialog firstmate cannot answer.
# bin/fm-claude-trust.sh owns the structural scope test for both shapes and
# refuses anything that is neither this project's own isolated worktree nor a
# seeded secondmate home marked for this id; a refusal blocks the spawn rather
# than launching a worker that would wedge. Refusing here rather than beside the
# arm keeps this in the same class as the two worktree refusals just above: no
# temp root, no retired relaunch wiring and no busy record exists yet to strand,
# so the refusal names the endpoint the same way they do and leaves nothing else
# behind.
case "$HARNESS" in
claude*)
  if [ "$INSTALLATION" = 1 ]; then
    spawn_trust_args=(--installation-scout "$WT" "$ID")
  elif [ "$KIND" = host ]; then
    spawn_trust_args=(--host-task "$WT" "$DATA/$ID")
  elif [ "$KIND" = secondmate ]; then
    spawn_trust_args=(--secondmate-home "$PROJ_ABS" "$ID")
  else
    spawn_trust_args=("$WT" "$PROJ_ABS")
  fi
  if ! FM_HOME="$FM_HOME" FM_DATA_OVERRIDE="$DATA" FM_STATE_OVERRIDE="$STATE" \
    "$FM_ROOT/bin/fm-claude-trust.sh" "${spawn_trust_args[@]}" >/dev/null; then
    fm_spawn_permission_wait claude-trust 'Claude workspace trust refused the requested scope.' || exit 1
    echo "error: could not pre-register Claude workspace trust for $WT; refusing to launch a claude worker that would wedge on the trust dialog; $(spawn_endpoint_hint)" >&2
    exit 1
  fi
  ;;
esac

# Per-task temp root: ${TMPDIR:-/tmp}/fm-<id>/ with Go's build temp at gotmp/. Go won't
# create GOTMPDIR, so mkdir before it is used; fm-cleanup owns scratch removal.
# Nested so other per-task temp can live alongside
# later, and cleanup checks that same deterministic path. GOTMPDIR (not TMPDIR) is the
# targeted knob: TMPDIR is too broad (affects every program's temp, not just Go's).
# The root is private (0700) because its path is predictable under a shared
# temporary root: a root that already exists is reused only as a real directory owned by
# this user and writable by nobody else, then tightened, so no other local user
# can plant or swap a file in it. The staged launch command lives in a sibling
# directory namespaced by home identity, not in this shared per-id root.
fm_diag_flow_step wiring 2>/dev/null || :
TASK_TMP="${TMPDIR:-/tmp}/fm-$ID"
# A relaunch keeps its existing namespace if present so its scratch and launch
# files remain addressable even if the caller changed TMPDIR.
if [ "$RELAUNCH" -eq 1 ]; then
  prior_task_tmp=$(fm_meta_get "$RELAUNCH_META" tasktmp)
  if [ -n "$prior_task_tmp" ] && { [ -e "$prior_task_tmp" ] || [ -L "$prior_task_tmp" ]; }; then
    TASK_TMP=$prior_task_tmp
  fi
fi
if ! (umask 077 && mkdir "$TASK_TMP") 2>/dev/null; then
  if [ -L "$TASK_TMP" ] || [ ! -d "$TASK_TMP" ] || [ ! -O "$TASK_TMP" ] ||
    [ -n "$(find "$TASK_TMP" -prune \( -perm -g=w -o -perm -o=w \) -print 2>/dev/null)" ] ||
    ! chmod 700 "$TASK_TMP"; then
    echo "error: task temp root $TASK_TMP already exists and is not a private directory owned by this user; refusing to stage the launch command there; inspect and remove it, then retry" >&2
    exit 1
  fi
fi
mkdir -p "$TASK_TMP/gotmp"
# Per-task persistent work root: data/<id>/work survives reboots, unlike the
# temp root above, so labs and copies a later step or a resume needs live there.
# bin/fm-cleanup.sh deletes it once the task is closed.
TASK_WORK="$DATA/$ID/work"
(umask 077 && mkdir -p "$TASK_WORK") || {
  echo "error: could not create the task work root $TASK_WORK" >&2
  exit 1
}

# Per-harness turn-end hook where enabled: a file that touches
# state/<id>.turn-ended when the agent finishes a turn. Worktree-resident hooks
# and token pointers stay out of git's view so they never block teardown's dirty
# check or leak into a commit.
mkdir -p "$STATE"
STATE_REAL=$(cd "$STATE" && pwd -P)
TURNEND="$STATE_REAL/$ID.turn-ended"
exclude_path() {
  [ "$KIND" != host ] && [ "$INSTALLATION" != 1 ] || return 0
  local rel=$1 EXCL
  # git rev-parse --git-path is relative to the repository, not to this
  # process's cwd. A caller sitting in another worktree must not mkdir
  # against its own .git file.
  EXCL=$(git -C "$WT" rev-parse --git-path info/exclude 2>/dev/null || true)
  [ -n "$EXCL" ] || return 0
  case "$EXCL" in
    /*) ;;
    *) EXCL="$WT/$EXCL" ;;
  esac
  mkdir -p "$(dirname "$EXCL")"
  grep -qxF "$rel" "$EXCL" 2>/dev/null || echo "$rel" >>"$EXCL"
}
if [ "$RELAUNCH" -eq 1 ]; then
  # Retire the previous incarnation's per-task harness wiring before arming the
  # new one. Without this, a harness switch would leave the old adapter's hook
  # files and turn-end token registry entries behind, and even a same-harness
  # relaunch would orphan the retired busy generation's token
  # (bin/fm-control-lib.sh owns where those artifacts live).
  clear_relaunch_harness_wiring "$RELAUNCH_PRIOR_HARNESS" "$WT" "$STATE_REAL" "$ID" "$KIND" || {
    echo "error: could not retire $RELAUNCH_PRIOR_HARNESS wiring for task $ID; refusing to arm the replacement" >&2
    exit 1
  }
fi
if [ "$RELAUNCH" -eq 1 ]; then
  RELAUNCH_REPLACEMENT_PENDING=1
  RELAUNCH_REPLACEMENT_HARNESS=$HARNESS
  RELAUNCH_REPLACEMENT_STATE=$STATE_REAL
  RELAUNCH_REPLACEMENT_WT=$WT
fi
# Arm the semantic busy-state contract (bin/fm-busy-lib.sh) for every
# adapter with a verified semantic source, including a --secondmate launch.
# The parent watcher reads this home's record; skipping the arm left a
# tmux-backed mate's active-turn gate unable to return busy. The launch
# brief sent below IS a submitted turn, so the seed record is busy/fm-spawn.
# The minted gen is embedded into each adapter's wiring so an event from a
# superseded incarnation is rejected as stale. A secondmate's hooks update this
# record without touching the parent's turn-ended marker. Raw Claude launches
# carry no --settings flag and leave their busy verdict unarmed.
busy_notify_turnend=true
WIRING_HARNESS=$HARNESS
if [ "$KIND" = secondmate ]; then
  busy_notify_turnend=false
  if [ "$RAW_LAUNCH" -ne 0 ]; then
    case "$HARNESS" in
    claude*  )
      WIRING_HARNESS=
      if [ -e "$STATE_REAL/$ID.busy-gen" ]; then
        "$FM_ROOT/bin/fm-busy-event.sh" retire "$STATE_REAL" "$ID" --current-gen || {
          echo "error: failed to retire the earlier busy-state contract for $ID" >&2
          exit 1
        }
      fi
      ;;
    esac
    case "$HARNESS" in
    claude*) rm -f "$WT/.fm-busy-stop" ;;
    esac
  fi
fi
BUSY_GEN=
  case "$WIRING_HARNESS" in
  codex*)
    if fm_busy_codex_semantic_source; then
      echo "error: codex semantic busy-state wiring is not implemented; extend the probe only together with verified wiring" >&2
      exit 1
    fi
    ;;
  esac
  case "$WIRING_HARNESS" in
  codex*)
    if [ "$HARNESS" = codex ] && [ "$KIND" != secondmate ] && [ "$RAW_LAUNCH" -eq 0 ]; then
      # A generation binds the pull source; unlike hook adapters, launch alone
      # proves no activity. Unsupported capabilities still launch and stay unknown.
      BUSY_GEN=$("$FM_ROOT/bin/fm-busy-event.sh" arm "$STATE_REAL" "$ID" \
        --state unknown --event codex-awaiting-session) || exit 1
      [ "$RELAUNCH" -ne 1 ] || RELAUNCH_REPLACEMENT_BUSY_GEN=$BUSY_GEN
    elif [ -e "$STATE_REAL/$ID.busy-gen" ]; then
      # An unsupported replacement must not inherit a previous worker's source.
      "$FM_ROOT/bin/fm-busy-event.sh" retire "$STATE_REAL" "$ID" --current-gen || exit 1
    fi
    ;;
  claude*  )
    # opencode arms on every detected major: OpenCode 2 and the OpenCode 1 /
    # undetected->1.x path both provision a busy-state plugin below that needs
    # this gen, so gating the arm on major >= 2 would leave OpenCode 1 without
    # the busy-state wiring it had before the OpenCode 2 port.
    BUSY_GEN=$("$FM_ROOT/bin/fm-busy-event.sh" arm "$STATE_REAL" "$ID") || {
      echo "error: failed to arm the busy-state contract for $ID" >&2
      exit 1
    }
    [ "$RELAUNCH" -ne 1 ] || RELAUNCH_REPLACEMENT_BUSY_GEN=$BUSY_GEN
    ;;
  esac
  if [ "$RELAUNCH" -eq 1 ] && [ "$KIND" != secondmate ]; then
    python3 "$FM_ROOT/bin/fm-worker-relay.py" --retire "$STATE_REAL" "$ID" "$BUSY_GEN" || exit 1
  fi
  worker_relay_cmd=:
  relay_checker=
  if [ "$KIND" != secondmate ] && { [ "$HARNESS" = codex ] || [ "$HARNESS" = claude ]; }; then
    relay_checker=$(python3 "$FM_ROOT/bin/fm-worker-relay.py" --checker "$FM_HOME" 2>/dev/null) || relay_checker=
    worker_relay_cmd="FM_CONFIG_OVERRIDE=$(shell_quote "$CONFIG") python3 $(shell_quote "$FM_ROOT/bin/fm-worker-relay.py") $(shell_quote "$FM_HOME") $(shell_quote "$STATE_REAL") $(shell_quote "$ID") $(shell_quote "$BUSY_GEN") $(shell_quote "${relay_checker:-${FM_RELAY_CHECK:-}}")"
  fi
  case "$WIRING_HARNESS" in
  claude*)
    # Semantic busy-state hooks (bin/fm-busy-lib.sh): UserPromptSubmit opens
    # a turn; Stop (normal completion), StopFailure (API-error turn end),
    # and SessionEnd (process shutdown) all close it, so an abnormal end can
    # never leave a stale busy record. Claude fires no hook for a manual
    # interrupt: fm-control preserves the adapter-owned state, while the
    # legacy fm-send --key Escape path records idle/fm-interrupt. Stop keeps
    # the turn-ended NOTIFICATION touch for the watcher. A secondmate gets no
    # Stop hook here: its home's tracked Stop guard (bin/fm-turnend-guard.sh)
    # can block a Stop into a continuation that fires no UserPromptSubmit,
    # and Claude runs Stop hooks in parallel, so the guard is that mate's only
    # Stop writer, reading this gen from .fm-busy-stop. A home whose guard
    # predates .fm-busy-stop would never close the turn, so that launch keeps
    # the ordinary Stop idle hook, without the parent turn-ended touch. Every
    # hook command tolerates a refused event (|| true) so a stale-gen writer
    # can never break Claude's own lifecycle.
    # Every task's hooks go in the firstmate-owned state/<id>.claude-settings.json
    # passed through --settings. Claude Code merges hook entries across settings
    # files (https://code.claude.com/docs/en/hooks) and keeps any key the flag
    # omits (https://code.claude.com/docs/en/cli-reference), so the repository's
    # settings.local.json and project hooks remain intact.
    busy_cmd_prefix="$(shell_quote "$FM_ROOT/bin/fm-busy-event.sh") apply $(shell_quote "$STATE_REAL") $(shell_quote "$ID")"
    busy_suffix="--gen $(shell_quote "$BUSY_GEN") --source claude-hook"
    session_cmd="python3 $(shell_quote "$FM_ROOT/bin/fm_task_sessions.py") bind $(shell_quote "$STATE_REAL") $(shell_quote "$ID") $(shell_quote "$BUSY_GEN")"
    usage_cmd="python3 $(shell_quote "$FM_ROOT/bin/fm_task_usage.py") refresh $(shell_quote "$DATA/$ID")"
    j_submit=$(json_escape "$busy_cmd_prefix busy $busy_suffix --event user-prompt-submit 2>/dev/null || true; $session_cmd || true")
    j_stopfail=$(json_escape "$busy_cmd_prefix idle $busy_suffix --event stop-failure 2>/dev/null || true; $usage_cmd || true")
    j_sessionend=$(json_escape "$busy_cmd_prefix idle $busy_suffix --event session-end 2>/dev/null || true; $usage_cmd || true")
    # A permission dialog Claude Code shows even under bypass (its built-in
    # protected operations) writes an immediate keyed blocker to the status
    # file, and the next tool result, prompt, or stop clears it
    # (bin/fm-permission-wait-hook.sh owns both lines).
    perm_cmd="$(shell_quote "$FM_ROOT/bin/fm-permission-wait-hook.sh")"
    perm_args="$(shell_quote "$STATE_REAL") $(shell_quote "$ID")"
    j_perm_open=$(json_escape "$perm_cmd open $perm_args || true")
    j_perm_clear=$(json_escape "$perm_cmd clear $perm_args || true")
    perm_clear_hook="{\"type\":\"command\",\"command\":\"$j_perm_clear\"}"
    perm_entries="\"PermissionRequest\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"$j_perm_open\"}]}],\"PostToolUse\":[{\"hooks\":[$perm_clear_hook]}],\"PostToolUseFailure\":[{\"hooks\":[$perm_clear_hook]}],"
    stop_entry=
    if [ "$KIND" = secondmate ] && grep -qF '.fm-busy-stop' "$WT/bin/fm-turnend-guard.sh" 2>/dev/null; then
      {
        printf 'writer=%s\n' "$FM_ROOT/bin/fm-busy-event.sh"
        printf 'state=%s\n' "$STATE_REAL"
        printf 'id=%s\n' "$ID"
        printf 'gen=%s\n' "$BUSY_GEN"
      } >"$WT/.fm-busy-stop"
      exclude_path '.fm-busy-stop'
    else
      stop_turnend=
      if [ "$busy_notify_turnend" = true ]; then
        stop_turnend="touch $(shell_quote "$TURNEND"); "
      fi
      j_stop=$(json_escape "${stop_turnend}$busy_cmd_prefix idle $busy_suffix --event stop 2>/dev/null || true; $usage_cmd || true; $worker_relay_cmd")
      stop_entry="\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"$j_stop\"},$perm_clear_hook]}],"
    fi
    hooks_json="\"hooks\":{\"UserPromptSubmit\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"$j_submit\"},$perm_clear_hook]}],${stop_entry}${perm_entries}\"StopFailure\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"$j_stopfail\"}]}],\"SessionEnd\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"$j_sessionend\"}]}]}"
    session_keys='"feedbackDrafts":"off","autoCompactEnabled":false,'
    if [ "$KIND" = ship ] || [ "$KIND" = scout ]; then
      # Native @AGENTS.md imports are deduplicated when both files load.
      session_keys="$session_keys\"pluginConfigs\":{\"cc-plugin-agents-md@builtin\":{\"options\":{\"instructionFiles\":\"claude-md-and-agents-md\"}}},"
    fi
    if [ "$KEEP_AI_TRAILERS" != 1 ]; then
      session_keys="$session_keys\"attribution\":{\"commit\":\"\",\"pr\":\"\",\"sessionUrl\":false},"
    fi
    printf '{%s%s}\n' "$session_keys" "$hooks_json" >"$STATE_REAL/$ID.claude-settings.json"
    if [ -n "${relay_checker:-}" ]; then
      python3 "$FM_ROOT/bin/fm-claude-context.py" setup "$STATE_REAL/$ID.claude-settings.json" \
        "$WT" "${WORKER_ACCOUNT_ROOT:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}}" \
        "$STATE_REAL/$ID.$BUSY_GEN.claude-context.json" || exit 1
    fi
    ;;
  codex*)
    # Hookless pull source; the launch helper owns the verified native Linux
    # capability and process/session binding. Secondmates and raw launches keep
    # their existing launch and unknown semantics. notify remains a notification.
    ;;
  esac

# Per-task git hooksPath that strips AI commit trailers at the commit object.
# Installed for every kind, including secondmate; attribution retention only
# disables the message strip. Cursor and other non-Claude runtimes inject the trailer
# after the typed message, so the typed message is not the object. When
# installed, the pane receives this directory via GIT_CONFIG_* below, which
# overrides a project's husky core.hooksPath without rewriting it; the installer
# chains the previous hooks so they still run. Real secondmate
# homes are firstmate clones; a launch whose worktree is not git fails closed
# rather than shipping a runtime that cannot strip.
# External-review ships retain their origin/namespace restriction.
GIT_HOOKS_DIR="$STATE_REAL/$ID.git-hooks"
GIT_HOOKS_INSTALLED=0
if [ "$KIND" = host ] || [ "$INSTALLATION" = 1 ]; then
  : # Scratch tasks have no Git repository or publication lifecycle.
elif [ "$EXTERNAL_REVIEW" = 1 ]; then
  PUSH_GUARD_FILE="$STATE_REAL/$ID.push-guard"
  guard_args=("$PUSH_GUARD_FILE" "$WT" "$BRANCH" "$(fm_ship_branch_prefix "$BRANCH" "$ID")")
  [ -z "$EXTERNAL_BACKUP_REMOTE" ] || guard_args+=("$EXTERNAL_BACKUP_REMOTE" "$EXTERNAL_BACKUP_PREFIX")
  strip_args=()
  [ "$KEEP_AI_TRAILERS" = 0 ] || strip_args=(--no-strip)
  fm_spawn_extension git-hook-args || exit 1
  { "$FM_ROOT/bin/fm-git-push-guard.sh" write "${guard_args[@]}" \
    && "$FM_ROOT/bin/fm-git-strip-ai-trailers.sh" install "${strip_args[@]+"${strip_args[@]}"}" \
      --push-guard "$PUSH_GUARD_FILE" "$GIT_HOOKS_DIR" "$WT"; } || {
    echo "error: could not install the external-review push guard hooks for $ID" >&2
    exit 1
  }
  GIT_HOOKS_INSTALLED=1
else
  strip_args=()
  [ "$KEEP_AI_TRAILERS" = 0 ] || strip_args+=(--no-strip)
  fm_spawn_extension git-hook-args || exit 1
  "$FM_ROOT/bin/fm-git-strip-ai-trailers.sh" install "${strip_args[@]+"${strip_args[@]}"}" "$GIT_HOOKS_DIR" "$WT" || {
    echo "error: could not install the git hooks for $ID" >&2
    exit 1
  }
  GIT_HOOKS_INSTALLED=1
fi

# Delivery posture recorded in meta so fm-teardown's safety check and the
# validate/merge stages can branch on it. A ship task carries the explicit
# per-task decision validated above; a secondmate's posture is fixed; a scout
# records none at all, because its deliverable is a report rather than a merge
# (fm-teardown.sh defaults an absent mode to no-mistakes, and fm-promote.sh
# requires an explicit mode when a scout is promoted to a ship task).
if [ "$KIND" = secondmate ]; then
  MODE=secondmate
  YOLO=off
  : "${SECONDMATE_PROJECTS:=}"
elif [ "$KIND" = scout ] || [ "$KIND" = host ]; then
  MODE=
  YOLO=
fi

# Resolve the optional default-off W3C trace context (bin/fm-trace-context-lib.sh,
# docs/configuration.md): the one carrier both recorded in meta and injected into
# the pane, so an observer reads exactly what the child receives. Empty only when
# disabled or on entropy/validation failure. Reuses this task's already-recorded
# value on relaunch; any other spawn roots a fresh trace, never adopting this
# process's own ambient TRACEPARENT, so each routed task is its own trace
# boundary even under a persistent supervisor. Never aborts the spawn and adds
# only the cost of reading a few bytes of entropy.
#
# The session-start path owns input resolution. Spawn consumes only the frozen
# home-session state and reuses it for the carrier and Secondmate launch prefix.
#
# A remote secondmate launch is the one case where this process is not the home
# that owns the task's identity: the parent home resolved and will record the
# carrier, and this host only delivers it. The validated --traceparent value
# then IS the decision, so the enablement snapshot handed to the new Secondmate
# agrees with the carrier it receives exactly as on the local path.
if [ "$TRACEPARENT_SET" -eq 1 ]; then
  SPAWN_TRACE_EFFECTIVE=on
  SPAWN_TRACEPARENT=$TRACEPARENT_ARG
else
  SPAWN_TRACE_EFFECTIVE=$(fm_trace_context_session_effective "$STATE/.trace-context-effective")
  if [ "$SPAWN_TRACE_EFFECTIVE" = on ]; then
    SPAWN_TRACEPARENT=$(FM_TRACE_CONTEXT=on fm_trace_context_resolve "$CONFIG" "$STATE/$ID.meta" || true)
  else
    SPAWN_TRACEPARENT=
  fi
fi

fm_diag_flow_step publish 2>/dev/null || :
META_WINDOW=$T
SPAWN_GEN="s$(date +%s).${BASHPID:-$$}.$RANDOM"
SPAWN_META_PATH="$STATE/$ID.meta"
if [ "$SPAWN_META_LOCK_HELD" != 1 ]; then
  SPAWN_META_LOCK=$(fm_meta_lock_path "$STATE/$ID.meta") || exit 1
  fm_lock_acquire_wait "$SPAWN_META_LOCK"
  SPAWN_META_LOCK_HELD=1
fi
if [ "$RELAUNCH" -eq 1 ]; then
  SPAWN_META_TMP="$STATE/.$ID.meta.relaunch.${BASHPID:-$$}"
else
  SPAWN_META_TMP="$STATE/.$ID.meta.spawn.${BASHPID:-$$}"
  SPAWN_FRESH_COMMIT_PENDING=1
fi
SPAWN_META_PATH=$SPAWN_META_TMP
preserve_relaunch_meta() {
  awk -F= '
    BEGIN {
      split("window endpoint_task_id worktree project installation_audit harness kind mode yolo branch tasktmp base_branch upstream_consent forge backup_remote backup_prefix model effort opencode_version account account_provider busy_gen spawn_gen scope_authority_gen process_scope spawned_at sessions_file status_start_bytes approval_mode traceparent backend herdr_session herdr_workspace_id herdr_tab_id herdr_pane_id orca_worktree_id terminal cmux_workspace_id cmux_surface_id home projects control_relaunch_tx polytoken_session polytoken_port polytoken_credential", keys, " ")
      for (i in keys) owned[keys[i]] = 1
    }
    !($1 in owned) && $1 != "ledger_origin_gen"
  ' "$RELAUNCH_META"
}
{
  echo "window=$META_WINDOW"
  echo "endpoint_task_id=$ID"
  echo "worktree=$WT"
  if [ "$INSTALLATION" = 1 ]; then echo "project="; echo "installation_audit=1"; else echo "project=$PROJ_ABS"; fi
  echo "harness=$HARNESS"
  if [ "$RAW_LAUNCH" = 0 ]; then
    case "$HARNESS" in
      claude) echo "approval_mode=$CLAUDE_PERMISSION_MODE" ;;
      codex) echo "approval_mode=$CODEX_APPROVAL_MODE" ;;
    esac
  fi
  echo "kind=$KIND"
  [ -z "$MODE" ] || echo "mode=$MODE"
  [ -z "$YOLO" ] || echo "yolo=$YOLO"
  [ -z "${BRANCH:-}" ] || echo "branch=$BRANCH"
  echo "tasktmp=$TASK_TMP"
  [ -z "$BASE_BRANCH" ] || echo "base_branch=$BASE_BRANCH"
  [ -z "$UPSTREAM_CONSENT" ] || echo "upstream_consent=$UPSTREAM_CONSENT"
  # Read by bin/fm-dod-lib.sh's ready-report gate; absent on every other forge.
  [ "$EXTERNAL_REVIEW" = 0 ] || echo "forge=external"
  [ -z "$EXTERNAL_BACKUP_REMOTE" ] || echo "backup_remote=$EXTERNAL_BACKUP_REMOTE"
  [ -z "$EXTERNAL_BACKUP_REMOTE" ] || echo "backup_prefix=$EXTERNAL_BACKUP_PREFIX"
  echo "model=${MODEL:-default}"
  echo "effort=${EFFORT:-default}"
  echo "sessions_file=$DATA/$ID/sessions.jsonl"
  # The detected OpenCode major, recorded so fm-control sends the exit key this
  # agent's TUI understands. Written only when a version was resolved, so a
  # non-opencode or undetectable task record stays byte-identical.
  # The worker account pin, only when this home declares one, so an unpinned
  # task record stays byte-identical.
  [ -z "$WORKER_ACCOUNT" ] || echo "account=$WORKER_ACCOUNT_DECLARED"
  [ -z "$WORKER_ACCOUNT_PROVIDER" ] || echo "account_provider=$WORKER_ACCOUNT_PROVIDER"
  [ -z "${BUSY_GEN:-}" ] || echo "busy_gen=$BUSY_GEN"
  echo "spawn_gen=$SPAWN_GEN"
  [ -z "$RESUME_SCOPE_GEN" ] || [ "$KIND" = secondmate ] || echo "scope_authority_gen=$RESUME_SCOPE_GEN"
  [ "$KIND" = secondmate ] || echo "process_scope=$STATE_REAL/$ID:$SPAWN_GEN"
  # Original attempt boundary, never reconstructed from the incarnation token.
  printf 'spawned_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  # Same-second relaunches must not inherit a declaration already in this log.
  if [ -f "$STATE/$ID.status" ]; then
    printf 'status_start_bytes=%s\n' "$(wc -c < "$STATE/$ID.status" | tr -d '[:space:]')"
    if [ "$RELAUNCH" -eq 1 ] && [ "$KIND" != secondmate ]; then
      previous_event=$(last_status_line "$STATE/$ID.status")
      case "$(status_line_verb "$previous_event")" in
        done|failed)
          previous_generation=''
          fm_meta_get "$RELAUNCH_META" spawn_gen previous_generation
          event_owner=$(fm_terminal_event_owner "$RELAUNCH_META" "$STATE/$ID.status" \
            "$previous_event" "$previous_generation")
          [ -z "$event_owner" ] || printf 'ledger_origin_gen=%s\n' "$event_owner" ;;
      esac
    fi
  else
    printf 'status_start_bytes=0\n'
  fi
  # Default-off writes no traceparent= line.
  # backend= is written only for a non-default (non-tmux) backend, so the
  # default path's meta stays byte-identical (absent backend= means tmux;
  # data/fm-backend-design-d7's P1 compatibility contract).
  [ "$BACKEND" = tmux ] || echo "backend=$BACKEND"
  if [ "$BACKEND" = herdr ]; then
    echo "herdr_session=$HERDR_SES"
    echo "herdr_workspace_id=$HERDR_WORKSPACE_ID"
    echo "herdr_tab_id=$HERDR_TAB_ID"
    echo "herdr_pane_id=$HERDR_PANE_ID"
    [ "${HERDR_PROJECTED:-0}" = 1 ] || [ -z "${HERDR_FLAT_REASON:-}" ] || echo "herdr_flat_reason=$HERDR_FLAT_REASON"
  fi
  if [ "$KIND" = secondmate ]; then
    echo "home=$PROJ_ABS"
    echo "projects=$SECONDMATE_PROJECTS"
  fi
  if [ "$RELAUNCH" -eq 1 ]; then
    preserve_relaunch_meta
  fi
  if [ "$SPAWN_CONTROL_PARENT" = 1 ] && [ -n "${FM_CONTROL_RELAUNCH_TX:-}" ]; then
    echo "control_relaunch_tx=$FM_CONTROL_RELAUNCH_TX"
  fi
} >"$SPAWN_META_PATH" || {
  echo "error: task record for $ID could not be prepared at $SPAWN_META_PATH" >&2
  exit 1
}
if [ "$RELAUNCH" -eq 0 ]; then
  if ! fm_backlog_atomic_transition publish "$SPAWN_META_TMP" "$STATE/$ID.meta" "task record" "$STATE"; then
    echo "error: task record for $ID could not be published ($FM_BACKLOG_TRANSITION_ERROR)" >&2
    exit 1
  fi
  SPAWN_META_TMP=
fi

# Fuse the backlog In-flight transition into the publication that just created
# the record (bin/fm-backlog-transition-lib.sh owns the invariant). It runs under
# this task's own meta lock, so a steer or teardown racing the same id stays
# serialized exactly as before. The call itself is deferred to the final commit
# point below so every earlier launch-delivery failure remains unwindable.
spawn_commit_backlog_transition() {
  [ "$BACKLOG_TRANSITION" = 1 ] || return 0
  [ "$SPAWN_WORK_COMMITTED" = 0 ] || return 0
  fm_backlog_atomic_transition dispatch "$STATE/$ID.meta" "$DATA" "$ID" "$STATE" "$RELAUNCH"
}

# The deferred-signal exit path's preservation report. A claim about preserved
# state is only trustworthy if that state is read back after the commit: the
# commit's own exit status has been observed to agree with a row that did not
# actually move (fm-yi4j evidence, 2026-09-05). This re-reads the paired record
# and the backlog row under the same per-task lock as the commit, repairs a row
# the commit believed it moved, and sets SPAWN_PRESERVED_CLAIM to exactly what
# was verified or attempted - never intent phrased as outcome.
spawn_report_preserved_state() {
  local repair_error=
  if ! fm_backlog_record_present "$STATE/$ID.meta" "task record" "$STATE"; then
    SPAWN_PRESERVED_CLAIM="preservation could not be verified: its paired task record is missing; close out its backlog item by hand"
    return 1
  fi
  if ! fm_backlog_row_probe "$DATA" "$ID"; then
    if [ "$FM_BACKLOG_ROW_RESULT" = not_found ]; then
      SPAWN_PRESERVED_CLAIM="preservation could not be verified: its backlog item was not found; close out its paired task record by hand"
    else
      SPAWN_PRESERVED_CLAIM="preservation could not be verified: its backlog item state is unreadable (${FM_BACKLOG_ROW_ERROR:-no error recorded}); close out its paired task record and backlog item by hand"
    fi
    return 1
  fi
  if { [ "$SPAWN_WORK_COMMITTED" = 1 ] && [ "${FM_BACKLOG_ROW_STATE%% *}" = in_flight ]; } ||
    fm_backlog_row_already_started "$FM_BACKLOG_ROW_STATE" "$RELAUNCH" "$FM_BACKLOG_ROW_HOLD_KIND"; then
    SPAWN_PRESERVED_CLAIM="verified preserved: its paired task record is present and its backlog item is In flight"
    return 0
  fi
  # The commit reported success, but the row does not read back In flight:
  # move it now under the same lock and verify the result before naming it.
  fm_backlog_start "$DATA" "$ID" || repair_error=$FM_BACKLOG_TRANSITION_ERROR
  if [ -z "$repair_error" ] &&
    fm_backlog_row_probe "$DATA" "$ID" &&
    fm_backlog_row_already_started "$FM_BACKLOG_ROW_STATE" "$RELAUNCH" "$FM_BACKLOG_ROW_HOLD_KIND"; then
    SPAWN_PRESERVED_CLAIM="its backlog item did not read back In flight after the commit; it was moved to In flight now and verified, together with its paired task record"
    return 0
  fi
  SPAWN_PRESERVED_CLAIM="preservation could not be verified: its backlog item reads ${FM_BACKLOG_ROW_STATE:-unreadable}${repair_error:+, and moving it to In flight failed ($repair_error)}; close out its paired task record and backlog item by hand"
  return 1
}

if [ "$RELAUNCH" -eq 1 ]; then
  SPAWN_META_PUBLISH_STARTED=1
  if ! fm_backlog_atomic_transition publish "$SPAWN_META_TMP" "$STATE/$ID.meta" "task record" "$STATE"; then
    echo "error: replacement task record for $ID could not be published ($FM_BACKLOG_TRANSITION_ERROR)" >&2
    exit 1
  fi
  RELAUNCH_REPLACEMENT_PENDING=0
  SPAWN_META_PUBLISH_STARTED=0
  SPAWN_META_TMP=
  # The published replacement record now names the endpoint it created.
  SPAWN_ENDPOINT_CREATED=0
fi
# A dispatch or relaunch keeps the per-task meta lock through launch delivery.
# The backlog mutation is deliberately the final fallible commit below, so
# teardown cannot remove a relaunched record while its replacement worker is
# still being delivered, cannot observe or complete a fresh provisional record
# between its state check and `tasks-axi start`, and a delivery failure cannot
# follow a committed In-flight transition.
if [ "$SPAWN_TREEHOUSE_PROJECT_LOCK_HELD" = 1 ] && [ -z "$SAVED_BRANCH" ]; then
  SPAWN_TREEHOUSE_PROJECT_LOCK_HELD=0
  fm_lock_release "$SPAWN_TREEHOUSE_PROJECT_LOCK"
fi
if [ "$SPAWN_TASK_SET_LOCK_HELD" = 1 ] && [ "$pace_lane_launch" -eq 0 ]; then
  # Without pacing, metadata publication completes the task-set operation.
  SPAWN_TASK_SET_LOCK_HELD=0
  fm_lock_release "$SPAWN_TASK_SET_LOCK"
fi
python3 "$SCRIPT_DIR/fm_task_sessions.py" start "$STATE" "$ID" || echo "warning: session launch record failed for $ID" >&2
"$SCRIPT_DIR/fm-home-summary-refresh.sh" --request || true

sq_turnend=$(shell_quote "$TURNEND")
sq_opinput=$(shell_quote "$FM_ROOT/bin/fm-operational-input.sh")
sq_worktree=$(shell_quote "$WT")
MODELFLAG=$(model_flag_for_harness "$HARNESS" "$MODEL")
EFFORTFLAG=$(effort_flag_for_harness "$HARNESS" "$EFFORT" "$MODEL") || exit 1
# Only the control plane's parked-worker resume carries this UUID; never use
# --last, which could select a different task's conversation.
if [ -n "${FM_CONTROL_RESUME_SESSION:-}" ]; then
  [ "$RELAUNCH" = 1 ] && [ -f "$STATE/$ID.parked" ] || { echo 'error: native resume requires a parked task' >&2; exit 1; }
  case "$FM_CONTROL_RESUME_SESSION" in *[!0-9a-fA-F-]*|'') echo 'error: invalid resume session' >&2; exit 1 ;; esac
  case "$HARNESS" in
    codex) LAUNCH=${LAUNCH/codex /codex resume $FM_CONTROL_RESUME_SESSION --cd $sq_worktree } ;;
    claude) LAUNCH=${LAUNCH/claude /claude --resume $FM_CONTROL_RESUME_SESSION } ;;
    *) echo 'error: no native resume adapter' >&2; exit 1 ;;
  esac
fi
LAUNCH=${LAUNCH//__MODELFLAG__/$MODELFLAG}
LAUNCH=${LAUNCH//__EFFORTFLAG__/$EFFORTFLAG}
CODEX_ACTIVITY=
if [ "$HARNESS" = codex ] && [ -n "$BUSY_GEN" ]; then
  CODEX_ACTIVITY="python3 $(shell_quote "$FM_ROOT/bin/fm-codex-activity.py") launch $(shell_quote "$STATE_REAL") $(shell_quote "$ID") $(shell_quote "$BUSY_GEN") $(shell_quote "$WT") "
fi
LAUNCH=${LAUNCH//__CODEXACTIVITY__/$CODEX_ACTIVITY}
LAUNCH=${LAUNCH//__CLAUDEPERMFLAG__/$CLAUDE_PERM_FLAG}
case "$LAUNCH" in
*__CLAUDESETTINGS__*)
  LAUNCH=${LAUNCH//__CLAUDESETTINGS__/$(shell_quote "$STATE_REAL/$ID.claude-settings.json")}
  ;;
esac
LAUNCH=${LAUNCH//__CODEXAPPROVALFLAG__/$CODEX_APPROVAL_FLAG}
LAUNCH=${LAUNCH//__CODEXCONTEXTFLAGS__/$CODEX_CONTEXT_FLAGS}
if [ "$KEEP_AI_TRAILERS" = 1 ]; then
  LAUNCH=${LAUNCH//__CLAUDEATTRIBUTION__/}
else
  LAUNCH=${LAUNCH//__CLAUDEATTRIBUTION__/,'"attribution":{"commit":"","pr":"","sessionUrl":false}'}
fi
LAUNCH=${LAUNCH//__WORKERCONTRACT__/$(shell_quote "$FM_ROOT/worker/AGENTS.md")}
LAUNCH=${LAUNCH//__TURNEND__/$sq_turnend}
# Codex notify proves a normal turn completion only. Its classifier continues to
# use the bound rollout on Linux and stays unknown on unsupported surfaces.
codex_ledger=':'
if [ "$HARNESS" = codex ] && [ -n "$BUSY_GEN" ]; then
  codex_ledger="[ ! -e $(shell_quote "$CONFIG/fleet-ledger") ] || $(shell_quote "$FM_ROOT/bin/fm-busy-event.sh") apply $(shell_quote "$STATE_REAL") $(shell_quote "$ID") idle --gen $(shell_quote "$BUSY_GEN") --source codex-notify --event turn-complete"
fi
LAUNCH=${LAUNCH//__CODEXLEDGER__/$codex_ledger}
LAUNCH=${LAUNCH//__WORKERRELAY__/${worker_relay_cmd:-:}}

LAUNCH=${LAUNCH//__OPINPUT__/$sq_opinput}
case "$HARNESS" in
esac
LAUNCH=${LAUNCH//__WORKTREE__/$sq_worktree}
# One launch argument cannot exceed 128 KiB on Linux (MAX_ARG_STRLEN), and
# macOS bounds the whole command line near 1 MiB. A brief that grew past that
# through relays left its pane at a shell with "Argument list too long", so an
# inline brief over 96 KiB rides the record-backed doorbell below instead.
inline_brief=${inline_brief_template//__OPINPUT__/$sq_opinput}
if [ -n "${FM_BACKLOG_DISPATCH_DOCUMENTS:-}" ]; then
  # Add the evidence after parsing launch controls. The final check must
  # match the revision whose documents travel in the pinned launch record.
  {
    printf '\n# Reviewed implementation documents\n\nFollow the task brief for authorization and use these copies as supporting evidence.\n' &&
    jq -r '
      "\n## Plan document\n", (.plan | split("\n")[] | "> " + .),
      "\n## Review report\n", (.report | split("\n")[] | "> " + .)
    ' <<< "$FM_BACKLOG_DISPATCH_DOCUMENTS"
  } >>"$BRIEF" || exit 1
  FM_BACKLOG_DISPATCH_DOCUMENTS=
  LAUNCH=${LAUNCH//"$inline_brief"/__BRIEFDOORBELL__}
fi
case "$LAUNCH" in
*"$inline_brief"*)
  if [ "$(wc -c <"$BRIEF" | tr -d ' ')" -gt 98304 ]; then
    LAUNCH=${LAUNCH//"$inline_brief"/__BRIEFDOORBELL__}
  fi
  ;;
esac
if [ "$KIND" != secondmate ]; then
  BRIEF="$DATA/$ID/launch-brief.md"
  case "$LAUNCH" in
    *__BRIEFDOORBELL__*)
      brief_key=$(python3 "$SCRIPT_DIR/fm-launch-brief.py" pin "$STATE" "$DATA" "$ID" "${BRIEF_DRAFT##*/}") || {
        echo "error: could not pin the launch brief for $ID under $DATA" >&2
        exit 1
      }
      ;;
    *)
      mv -f -- "$BRIEF_DRAFT" "$BRIEF" || {
        echo "error: could not publish current launch contract for $SOURCE_BRIEF" >&2
        exit 1
      }
      ;;
  esac
  BRIEF_DRAFT=
fi
LAUNCH=${LAUNCH//__BRIEF__/$(shell_quote "$BRIEF")}
# A record-backed launch brief is published into the state dir of the pane
# receiving it, which for a secondmate is its own home, not this primary's.
case "$LAUNCH" in
*__BRIEFDOORBELL__*)
  if ! brief_doorbell=$(
    if [ "$KIND" = secondmate ]; then
      FM_STATE_OVERRIDE="$PROJ_ABS/state" "$FM_ROOT/bin/fm-operational-input.sh" record launch-brief <"$BRIEF"
    else
      FM_STATE_OVERRIDE="$STATE" "$FM_ROOT/bin/fm-operational-input.sh" launch-record "$ID" "$brief_key"
    fi
  ); then
    brief_opstate=$STATE
    [ "$KIND" != secondmate ] || brief_opstate="$PROJ_ABS/state"
    echo "error: could not publish the launch brief for $ID as an operational-inbox record under $brief_opstate; $HARNESS strips the typed operational marker, so the worker was not launched" >&2
    exit 1
  fi
  if [ "$KIND" != secondmate ]; then
    BRIEF_READ_SCOPE="export FM_STATE_OVERRIDE=$(shell_quote "$STATE") FM_DATA_OVERRIDE=$(shell_quote "$DATA") FM_TASK_ID=$(shell_quote "$ID"); "
  fi
  LAUNCH=${LAUNCH//__BRIEFDOORBELL__/"$(shell_quote "$brief_doorbell")"}
  ;;
esac
case "$LAUNCH" in
*__CLAUDEADDDIRS__*)
  CLAUDE_ADD_DIRS=$(claude_add_dirs_flag "$KIND" "$STATE" "$DATA" "$FM_ROOT" "$ID") || {
    echo "error: could not resolve the task-channel directories for $ID's claude --add-dir grant" >&2
    exit 1
  }
  if [ "$KIND" = ship ] || [ "$KIND" = scout ]; then
    # Native discovery stays in the task copy. Never expose the primary's
    # project configuration or replace .claude/skills to add shared skills.
    claude_native_dir=$(bash "$SCRIPT_DIR/fm-claude-native-skills.sh" "$WT" "$DATA/$ID") || {
      echo "warning: Claude shared skills could not be exposed; continuing with native project configuration and editing enabled" >&2
      claude_native_dir=
    }
    if [ -n "$claude_native_dir" ]; then
      CLAUDE_ADD_DIRS="$CLAUDE_ADD_DIRS--add-dir $(shell_quote "$claude_native_dir") "
    fi
  fi
  if [ "$KIND" = host ]; then
    for host_path in "${HOST_DECLARED[@]}"; do
      [ -d "$host_path" ] || host_path=$(dirname "$host_path")
      CLAUDE_ADD_DIRS="$CLAUDE_ADD_DIRS --add-dir $(shell_quote "$host_path") "
    done
  fi
  LAUNCH=${LAUNCH//__CLAUDEADDDIRS__/$CLAUDE_ADD_DIRS}
  ;;
esac
case "$HARNESS" in
claude | codex)
  LAUNCH="env -u CURSOR_AGENT -u CURSOR_INVOKED_AS -u GEMINI_CLI $LAUNCH"
  ;;
esac
# Crewmate panes are created by a long-lived tmux/herdr daemon that does not
# inherit firstmate's current environment, so a bare `claude` in the pane falls
# back to the default ~/.claude store even when firstmate itself runs under a
# different CLAUDE_CONFIG_DIR (for example a work-vs-personal subscription split).
# Forward firstmate's own resolved store onto the claude launch so the crewmate
# uses the same credential/config firstmate is authenticated with. Only when set;
# an unset value is the single-store default and needs no prefix.
# A home's worker account pin replaces that forwarding: the launch names the
# pinned root (or unsets the variable for the ordinary Claude account) and
# sheds the environment credentials Claude ranks above the root's login.
if [ -n "$WORKER_ACCOUNT" ]; then
  case "$HARNESS" in
  claude)
    if [ -n "$WORKER_ACCOUNT_ROOT" ]; then
      LAUNCH="$(fm_worker_account_claude_shed) CLAUDE_CONFIG_DIR=$(shell_quote "$WORKER_ACCOUNT_ROOT") $LAUNCH"
    else
      LAUNCH="$(fm_worker_account_claude_shed) -u CLAUDE_CONFIG_DIR $LAUNCH"
    fi
    ;;
  esac
elif [ "$HARNESS" = claude ] && [ -n "${CLAUDE_CONFIG_DIR:-}" ]; then
  LAUNCH="CLAUDE_CONFIG_DIR=$(shell_quote "$CLAUDE_CONFIG_DIR") $LAUNCH"
elif [ "$HARNESS" = codex ] && [ -n "${CODEX_HOME:-}" ]; then
  # A persistent terminal daemon must not substitute a different profile on
  # launch or resume. Forward only the configured directory, never its contents.
  codex_profile=$(cd -P -- "$CODEX_HOME" && pwd -P) || exit 1
  LAUNCH="CODEX_HOME=$(shell_quote "$codex_profile") $LAUNCH"
fi
if [ "$KIND" = secondmate ]; then
  sq_home=$(shell_quote "$PROJ_ABS")
  sq_primary_home=$(shell_quote "$FM_HOME")
  # Match fm_supervision_model: Claude's Stop hook owns between-turn auto-arm;
  # Codex keeps the persistent watcher.
  case "$HARNESS" in
  claude) supervision_model=autoarm ;;
  *) supervision_model=persistent ;;
  esac
  # Deliver the primary's EFFECTIVE trace-context decision as a normalized on/off
  # literal (never the raw FM_TRACE_CONTEXT string) so a FM_TRACE_CONTEXT override
  # on the primary reaches the secondmate's OWN workers, not just the copied
  # config/trace-context file: otherwise off would not disable them and on would
  # not enable them across the launch boundary (bin/fm-trace-context-lib.sh header).
  # Reuse the single frozen decision from the carrier resolution above so the
  # injected carrier and this on/off snapshot are guaranteed to agree.
  LAUNCH="FM_ROOT_OVERRIDE= FM_STATE_OVERRIDE= FM_DATA_OVERRIDE= FM_PROJECTS_OVERRIDE= FM_CONFIG_OVERRIDE= FM_PUBLIC_FOLLOWUP_PRIMARY_HOME=$sq_primary_home FM_HOME=$sq_home FM_TRACE_CONTEXT=$SPAWN_TRACE_EFFECTIVE FM_SUPERVISION_MODEL=$supervision_model $LAUNCH"
fi
# Implement the launch-delivery contract in this script's header. The full
# home-identity hash isolates equal task ids across homes, and the spawn token in
# the final filename keeps a buffered source line bound to this incarnation.
spawn_launch_home_token() {
  local home=$1 root hash
  root=$(cd "$home" 2>/dev/null && pwd -P) || root=$home
  if command -v shasum >/dev/null 2>&1; then
    hash=$(printf '%s' "$root" | shasum -a 256 | awk '{print $1}')
  elif command -v sha256sum >/dev/null 2>&1; then
    hash=$(printf '%s' "$root" | sha256sum | awk '{print $1}')
  else
    return 1
  fi
  case "$hash" in
    *[!0-9a-fA-F]*|'') return 1 ;;
  esac
  printf '%s' "$hash"
}
LAUNCH_HOME_TOKEN=$(spawn_launch_home_token "$FM_HOME") || LAUNCH_HOME_TOKEN=
if [ -z "$LAUNCH_HOME_TOKEN" ]; then
  echo "error: could not derive a home identity for the staged launch file" >&2
  exit 1
fi
case "$SPAWN_GEN" in
  *[!A-Za-z0-9.]*|'') echo "error: spawn incarnation token is not a usable launch-file nonce" >&2; exit 1 ;;
esac
LAUNCH_DIR="$(dirname "$TASK_TMP")/fm-$ID+$LAUNCH_HOME_TOKEN"
# Pane-scoped override: git in this worker reads our commit-msg strip without
# rewriting the project's core.hooksPath. GIT_CONFIG_* takes precedence over
# config files and is inherited by child git processes. Attribution retention
# disables only the message strip; project-hook chaining remains selected. An export statement inside the pane command carries the override
# across every step of a compound raw launch while firstmate's own git is unchanged.
# The helper appends after the GIT_CONFIG_COUNT entries the worker actually
# inherits (after any launch environment filtering), so credential.helper and
# other inherited entries survive, and writes a plain export statement into the
# private launch directory. The pane shell, fish included, only parses a simple
# command, &&, || and that export list. A bad inherited count returns from the
# sourced launch file before the worker runs, preserving the interactive pane
# and its visible error for inspection.
if [ "$GIT_HOOKS_INSTALLED" = 1 ]; then
  GIT_CONFIG_ENV_FILE=$(shell_quote "$LAUNCH_DIR/git-config.$SPAWN_GEN.sh")
  LAUNCH="$(shell_quote "$FM_ROOT/bin/fm-git-strip-ai-trailers.sh") env-file $(shell_quote "$GIT_HOOKS_DIR") $GIT_CONFIG_ENV_FILE && . $GIT_CONFIG_ENV_FILE || return 1 2>/dev/null || exit 1; $LAUNCH"
fi
# Every agent this fleet launches - crewmate, scout, and secondmate, on a fresh
# spawn and on a relaunch alike - runs with the compact-adviser kill switch on.
# This is an export statement rather than a forwarded ambient name or a
# command-prefix assignment, so it carries the value across an entire compound
# raw launch expression. A pane that never had it, and a remote host whose
# transport never carried it, both still start the agent with it set. It is
# unconditional, with no config file or flag gating it, and is inserted outside
# every generated launch prefix; relaunch trace cleanup may execute first but
# cannot change this value. The cleared-environment floor in the
# LAUNCH_ENV_PREFIX construction below sets it again at the `env -i` boundary,
# so under an enabled allowlist the switch is established before the wrapping
# `/bin/sh` starts rather than only inside the command that shell runs.
if [ "$LAVISH_AXI_HOST_CONFIG_PRESENT" = 1 ]; then
  LAUNCH="export LAVISH_AXI_HOST=$(shell_quote "$LAVISH_AXI_HOST"); $LAUNCH"
fi
# Every launch also exports the absolute path of this task's steering inbox, so
# the constant doorbell line (bin/fm-task-inbox-lib.sh) can name
# "$FM_TASK_INBOX" instead of a path that grows with the home's depth. Like the
# kill switch below it is an export statement, so it survives a compound raw
# launch and the launch-env-allowlist `env -i` wrapper.
LAUNCH="export FM_TASK_INBOX=$(shell_quote "$STATE_REAL/$ID.inbox"); $LAUNCH"
LAUNCH="$BRIEF_READ_SCOPE$LAUNCH"
if [ -n "${relay_checker:-}" ]; then
  LAUNCH="export FM_WORKER_RELAY_AUTOMATIC=1; $LAUNCH"
else
  LAUNCH="unset FM_WORKER_RELAY_AUTOMATIC; $LAUNCH"
fi
fm_spawn_extension launch || exit 1
LAUNCH="export COMPACT_ADVISER_DISABLE=1; $LAUNCH"
# When the live-harness gate has exported DISABLE_AUTOUPDATER into this spawn's
# own environment, carry it into the launch command text so Claude Code's
# auto-updater cannot rewrite the shared binary during a live run. Embedding the
# assignment - like COMPACT_ADVISER_DISABLE above - rather than leaning on
# ambient inheritance is what survives a pre-existing backend daemon that
# constructs the pane command without the gate's environment. It is gated on the
# value being set here so ordinary spawns are unchanged.
if [ -n "${DISABLE_AUTOUPDATER:-}" ]; then
  LAUNCH="export DISABLE_AUTOUPDATER=$(shell_quote "$DISABLE_AUTOUPDATER"); $LAUNCH"
fi
if [ -z "$SPAWN_TRACEPARENT" ] && [ "$RELAUNCH" -eq 1 ]; then
  LAUNCH="unset TRACEPARENT; $LAUNCH"
fi

spawn_record_traceparent() {
  local meta="$STATE/$ID.meta" status=0 acquired=0
  # Fresh publication still owns the lock. Relaunch deliberately uses a short
  # independent critical section so other metadata interfaces can serialize.
  if [ "$SPAWN_META_LOCK_HELD" != 1 ]; then
    SPAWN_META_LOCK=$(fm_meta_lock_path "$meta") || return 1
    fm_lock_acquire_wait "$SPAWN_META_LOCK"
    SPAWN_META_LOCK_HELD=1
    acquired=1
  fi
  SPAWN_META_TMP="$STATE/.$ID.meta.trace.${BASHPID:-$$}"
  if [ ! -f "$meta" ] || [ ! -w "$meta" ] ||
    ! awk -F= '$1 != "traceparent"' "$meta" >"$SPAWN_META_TMP" ||
    ! printf 'traceparent=%s\n' "$SPAWN_TRACEPARENT" >>"$SPAWN_META_TMP" ||
    ! fm_backlog_atomic_transition publish "$SPAWN_META_TMP" "$meta" "task record" "$STATE"; then
    status=1
    rm -f "$SPAWN_META_TMP" 2>/dev/null || true
  fi
  SPAWN_META_TMP=
  if [ "$acquired" = 1 ]; then
    fm_lock_release "$SPAWN_META_LOCK" || status=1
    SPAWN_META_LOCK_HELD=0
  fi
  return "$status"
}

# Export GOTMPDIR and FM_TASK_WORK into the crewmate's pane shell so the agent and every child
# process (go build, go test, ...) inherit it. Sent before the launch command so
# the env is set when the agent starts; the brief sleep lets the export land.
spawn_send_text_line "$T" "unset FM_SNAPSHOT_NOW FM_SNAPSHOT_NOW_EPOCH FM_CREW_STATE_META_OVERRIDE FM_CREW_STATE_STATUS_OVERRIDE"
spawn_send_text_line "$T" "export GOTMPDIR=$TASK_TMP/gotmp"
spawn_send_text_line "$T" "export FM_TASK_WORK=$(shell_quote "$TASK_WORK")"
# Export the compact-adviser kill switch into the pane shell through the same
# pre-launch channel, so later commands in that shell inherit it too. The launch
# command independently establishes the value for the agent process itself.
spawn_send_text_line "$T" "export COMPACT_ADVISER_DISABLE=1"
if [ "$LAVISH_AXI_HOST_CONFIG_PRESENT" = 1 ]; then
  spawn_send_text_line "$T" "export LAVISH_AXI_HOST=$(shell_quote "$LAVISH_AXI_HOST")"
fi
# Mark the pane as a task worker so bin/fm-test-run.sh can refuse to run the
# suite in the repository's primary checkout. Ship and scout workers are the
# ones assigned an isolated worktree; a secondmate runs its own home instead.
# The id reached a validated bare-slug charset above, so it carries no shell
# syntax of its own.
if [ "$KIND" = ship ] || [ "$KIND" = scout ] || [ "$KIND" = host ]; then
  spawn_send_text_line "$T" "export FM_TASK_ID=$ID"
fi
# Send through the exact channel that already ships GOTMPDIR, so every backend
# and harness - ship, scout, and secondmate - gets it before launch. Skipped
# entirely when trace context is off.
if [ -n "$SPAWN_TRACEPARENT" ]; then
  if spawn_send_text_line "$T" "export TRACEPARENT=$SPAWN_TRACEPARENT"; then
    if ! spawn_record_traceparent; then
      LAUNCH="unset TRACEPARENT; $LAUNCH"
    fi
  else
    TRACE_SEND_STATUS=$?
    if [ "$TRACE_SEND_STATUS" -eq 2 ]; then
      echo "error: trace-context input could not be cleared for $W; refusing to append the launch command" >&2
      exit 1
    fi
    LAUNCH="unset TRACEPARENT; $LAUNCH"
  fi
fi
if [ "$KIND" != secondmate ]; then
  LAUNCH="export FM_WORKER_PROCESS_SCOPE=$(shell_quote "$STATE_REAL/$ID:$SPAWN_GEN"); $LAUNCH"
fi
if [ "$LAUNCH_ENV_ENABLED" = 1 ]; then
  LAUNCH_ENV_PREFIX='/usr/bin/env -i'
  LAUNCH_ENV_FORWARD_NAMES=$LAUNCH_ENV_NAMES
  # COMPACT_ADVISER_DISABLE is the intentional declarative floor-membership
  # entry; the explicit COMPACT_ADVISER_DISABLE=1 assignment below is the
  # authoritative setter.
  for env_name in HOME PATH USER LOGNAME SHELL TERM COLORTERM LANG LC_ALL LC_CTYPE \
    TMPDIR TMP TEMP GOTMPDIR TMUX TMUX_PANE HERDR_ENV HERDR_SESSION HERDR_SOCKET_PATH \
    HERDR_PANE_ID \
    TERM_PROGRAM \
    FM_TASK_ID COMPACT_ADVISER_DISABLE LAVISH_AXI_HOST \
    $LAUNCH_ENV_FORWARD_NAMES; do
    # Only validated names enter shell syntax. Values expand once, quoted, in
    # the pane shell and never become source text or spawn-process snapshots.
    # shellcheck disable=SC2016
    printf -v env_arg '${%s+"%s=$%s"}' "$env_name" "$env_name" "$env_name"
    LAUNCH_ENV_PREFIX="$LAUNCH_ENV_PREFIX $env_arg"
  done
  # COMPACT_ADVISER_DISABLE is retained by the floor loop above, which forwards
  # whatever the pane export set, and then pinned here to the one value Firstmate
  # launches on. The literal assignment comes last deliberately: `env` applies
  # assignments left to right, so this one wins over a forwarded pane value, and
  # it still delivers the switch on a pane whose export never landed. Unlike the
  # trace carrier below it carries no gate, so it is appended unconditionally.
  # Setting it here rather than relying on the assignment already carried by
  # $LAUNCH is what gives the wrapping `/bin/sh` itself the switch, not only the
  # agent command it runs.
  LAUNCH_ENV_PREFIX="$LAUNCH_ENV_PREFIX COMPACT_ADVISER_DISABLE=1"
  if [ -n "$SPAWN_TRACEPARENT" ]; then
    # shellcheck disable=SC2016
    LAUNCH_ENV_PREFIX="$LAUNCH_ENV_PREFIX "'${TRACEPARENT+"TRACEPARENT=$TRACEPARENT"}'
  fi
  LAUNCH="$LAUNCH_ENV_PREFIX /bin/sh -c $(shell_quote "$LAUNCH")"
fi
if [ "$KIND" = host ] || [ "$INSTALLATION" = 1 ]; then
  # Prevent Git discovery from walking out of ignored scratch into the home.
  # Applied after env filtering and as an export for compound launch commands.
  LAUNCH="export GIT_CEILING_DIRECTORIES=$(shell_quote "$DATA/$ID"); $LAUNCH"
fi
# A long-lived backend server can have inherited snapshot fixture overrides.
# Clear them again in the launch itself, including after an explicit allowlist.
LAUNCH="unset FM_SNAPSHOT_NOW FM_SNAPSHOT_NOW_EPOCH FM_CREW_STATE_META_OVERRIDE FM_CREW_STATE_STATUS_OVERRIDE; $LAUNCH"
# The wrapper owns temporary processes across all harnesses and backends,
# including children that detach or clear their environment on Linux.
if [ "$KIND" != secondmate ]; then
  liveness_config=$CONFIG
  case "$liveness_config" in /*) ;; *) liveness_config=$PWD/$liveness_config ;; esac
  fm_general_pause_admit "$STATE" "$ID" || exit $?
  LAUNCH="env FM_WORKER_PROCESS_SCOPE=$(shell_quote "$STATE_REAL/$ID:$SPAWN_GEN") python3 $(shell_quote "$FM_ROOT/bin/fm-worker-processes.py") run $(shell_quote "$STATE_REAL/$ID:$SPAWN_GEN") $(shell_quote "$LAUNCH") $(shell_quote "$FM_HOME") $(shell_quote "$liveness_config")"
fi
if ! (umask 077 && mkdir "$LAUNCH_DIR") 2>/dev/null; then
  if [ -L "$LAUNCH_DIR" ] || [ ! -d "$LAUNCH_DIR" ] || [ ! -O "$LAUNCH_DIR" ] ||
    [ -n "$(find "$LAUNCH_DIR" -prune \( -perm -g=w -o -perm -o=w \) -print 2>/dev/null)" ] ||
    ! chmod 700 "$LAUNCH_DIR"; then
    echo "error: task launch directory $LAUNCH_DIR already exists and is not a private directory owned by this user; refusing to stage the launch command there; inspect and remove it, then retry" >&2
    exit 1
  fi
fi
LAUNCH_FILE="$LAUNCH_DIR/launch.$SPAWN_GEN.sh"
LAUNCH_STAGE="$LAUNCH_DIR/.launch.$SPAWN_GEN.tmp"
if [ -e "$LAUNCH_FILE" ] || [ -L "$LAUNCH_FILE" ]; then
  echo "error: task launch file $LAUNCH_FILE already exists; refusing to replace it" >&2
  exit 1
fi
if ! (umask 077 && printf '%s\n' "$LAUNCH" >"$LAUNCH_STAGE" &&
  chmod 0600 "$LAUNCH_STAGE" && mv -f "$LAUNCH_STAGE" "$LAUNCH_FILE"); then
  rm -f "$LAUNCH_STAGE"
  echo "error: could not stage the launch command at $LAUNCH_FILE" >&2
  exit 1
fi
sleep 0.3
[ -z "$SAVED_BRANCH" ] || spawn_verify_preserved_branch || exit 1
if [ "$SPAWN_TREEHOUSE_PROJECT_LOCK_HELD" = 1 ]; then
  SPAWN_TREEHOUSE_PROJECT_LOCK_HELD=0
  fm_lock_release "$SPAWN_TREEHOUSE_PROJECT_LOCK"
fi
LAUNCH_SOURCE_TEXT=". $(shell_quote "$LAUNCH_FILE")"
fm_diag_flow_step launch 2>/dev/null || :
if [ "$BACKLOG_TRANSITION" = 1 ] &&
  { [ -n "$FM_BACKLOG_DISPATCH_PLAN" ] || fm_backlog_has_dispatch_plan "$DATA" "$ID" ||
    [ -n "${FM_WORK_DISPATCH_ORDER:-}" ] || [ -e "$DATA/work-structure.json" ] || [ -L "$DATA/work-structure.json" ]; }; then
  # Serialize the final recheck, delivery, and In-flight transition with
  # work controls. A pause that acquires the lock later sees an admitted worker.
  SPAWN_LAUNCH_ATTEMPT="$LAUNCH_DIR/attempt.$SPAWN_GEN"
  # 79 names a refusal before the locked command runs. Fresh automatic
  # dispatch can defer to its queue. Replacement has no such queue and
  # must keep trying while this is the only reason delivery cannot start.
  work_busy_secs=${FM_SPAWN_WORK_BUSY_SECS:-180}
  case "$work_busy_secs" in ''|*[!0-9]*) work_busy_secs=180 ;; esac
  work_busy_deadline=$(($(date +%s) + work_busy_secs))
  work_busy_err="$LAUNCH_DIR/work-busy.$SPAWN_GEN"
  work_busy_noticed=0
  while :; do
  delivery_rc=0
  (
    export BACKEND
    export -f spawn_send_literal spawn_send_key
    # shellcheck disable=SC2016 # The command takes all data as child arguments.
    FM_HOME="$FM_HOME" python3 "$SCRIPT_DIR/fm_work_lock.py" --busy-exit 79 "$DATA" bash -c '
      set -u
      SCRIPT_DIR=$1
      . "$SCRIPT_DIR/fm-backend.sh"
      fm_backend_source "$BACKEND" || exit 1
      . "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
      . "$SCRIPT_DIR/fm-backlog-transition-lib.sh"
      . "$SCRIPT_DIR/fm-autodispatch-pause-lib.sh"
      FM_BACKLOG_DISPATCH_WAIT=internal
      if fm_backlog_dispatch_check_work "$2" "$3" "$4" "$5" "$6"; then
        if [ "$FM_BACKLOG_DISPATCH_PLAN" != "${10}" ]; then
          echo "error: the reviewed implementation plan changed while staging $5" >&2
          if [ "${FM_AUTODISPATCH:-0}" = 1 ]; then exit 78; fi
          exit 1
        fi
      else
        rc=$?
        if [ "${FM_AUTODISPATCH:-0}" = 1 ]; then
          case "$FM_BACKLOG_DISPATCH_WAIT" in permission|dependency) exit 78 ;; esac
        fi
        exit "$rc"
      fi
      fm_general_pause_admit "$4" "$5" || exit "$?"
      (umask 077 && : > "$9") || exit 1
      spawn_send_literal "$7" "$8" || exit 1
      sleep 0.3
      spawn_send_key "$7" Enter || exit 1
      FM_TASKS_AXI_TIMEOUT=${FM_TASKS_AXI_TIMEOUT:-30}
      if ! fm_backlog_atomic_transition dispatch "$4/$5.meta" "$3" "$5" "$4" "$6" &&
        ! fm_backlog_atomic_transition dispatch "$4/$5.meta" "$3" "$5" "$4" "$6"; then
        echo "error: the launched worker could not be marked In flight ($FM_BACKLOG_TRANSITION_ERROR)" >&2
        exit 1
      fi
      printf "committed\n" > "$9"
    ' _ "$SCRIPT_DIR" "$CONFIG" "$DATA" "$STATE" "$ID" "$RELAUNCH" "$T" "$LAUNCH_SOURCE_TEXT" "$SPAWN_LAUNCH_ATTEMPT" "$FM_BACKLOG_DISPATCH_PLAN"
  ) 2>"$work_busy_err" || delivery_rc=$?
  if [ "$delivery_rc" = 79 ] && [ ! -f "$SPAWN_LAUNCH_ATTEMPT" ]; then
    if [ "$RELAUNCH" = 1 ] ||
      { [ "${FM_AUTODISPATCH:-0}" != 1 ] && [ "$(date +%s)" -lt "$work_busy_deadline" ]; }; then
      if [ "$work_busy_noticed" = 0 ]; then
        if [ "$RELAUNCH" = 1 ]; then
          echo "spawn: work controls are busy; waiting to deliver the replacement for $ID" >&2
        else
          echo "spawn: work controls are busy; waiting up to ${work_busy_secs}s to deliver $ID" >&2
        fi
        work_busy_noticed=1
      fi
      sleep 2
      continue
    elif [ "${FM_AUTODISPATCH:-0}" = 1 ]; then
      if [ "${FM_SPAWN_DEFERRED_RETRY:-0}" = 1 ]; then
        echo "deferred: work controls are busy; the saved dispatch of $ID was not delivered" >&2
      fi
      delivery_rc=78
    else
      delivery_rc=1
    fi
  fi
  cat "$work_busy_err" >&2
  rm -f -- "$work_busy_err"
  break
  done
  if [ -f "$SPAWN_LAUNCH_ATTEMPT" ]; then
    SPAWN_LAUNCH_SENT=1
    if grep -Fxq committed "$SPAWN_LAUNCH_ATTEMPT"; then
      SPAWN_WORK_COMMITTED=1
      SPAWN_FRESH_COMMIT_PENDING=0
    fi
    rm -f -- "$SPAWN_LAUNCH_ATTEMPT"
  fi
  SPAWN_LAUNCH_ATTEMPT=
  [ "$delivery_rc" -eq 0 ] || exit "$delivery_rc"
else
  SPAWN_LAUNCH_SENT=1
  spawn_send_literal "$T" "$LAUNCH_SOURCE_TEXT" || exit 1
  sleep 0.3
  spawn_send_key "$T" Enter || exit 1
fi
fm_diag_flow_step confirm 2>/dev/null || :
sleep 0.3
if [ "${HERDR_PROJECTED:-0}" -eq 1 ] || [ "$HERDR_PRESENTATION_ORDER_LOCK_HELD" = 1 ]; then
  HERDR_PROJECTION_ABORT_CLEANUP=0
  spawn_herdr_presentation_order_lock_release
fi
if [ "$pace_lane_launch" -eq 1 ]; then
  # The next admission must see this launch even if preparing it was slow.
  touch "$STATE/.last-lane-launch" ||
    echo "warning: could not record lane launch time for the next admission" >&2
  SPAWN_TASK_SET_LOCK_HELD=0
  fm_lock_release "$SPAWN_TASK_SET_LOCK"
fi
# The operator's standing approval covers the harness start-up dialogs that ask
# to trust their own or Firstmate's directory and hooks; the pane is read and
# those are answered so the agent reaches its brief (bin/fm-startup-dialogs.sh
# owns which dialogs and under which scope, and always exits 0).
case "$HARNESS" in
claude*|codex*)
  startup_dir=$WT
  [ "$KIND" != secondmate ] || startup_dir=$PROJ_ABS
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_STARTUP_DIALOGS_ALERT_ID="startup-dialog-$SPAWN_GEN" "$FM_ROOT/bin/fm-startup-dialogs.sh" "$BACKEND" "$T" "$HARNESS" "$startup_dir" 45 "fm-$ID" || true
  ;;
esac
if [ "$KIND" = secondmate ] && [ "${FM_SKIP_SECONDMATE_INHERIT:-0}" != 1 ]; then
  if ! fm_config_reread_discard_pending "$PROJ_ABS" "$ID" "$FM_HOME"; then
    if fm_config_reread_quarantine_pending "$PROJ_ABS" "$ID" "$FM_HOME"; then
      echo "CONFIG_REREAD: secondmate $ID: quarantined pre-relaunch generations after cleanup failure (destination=$PROJ_ABS/state/.fm-inherited-config-reread-quarantine source=$FM_HOME/state/.fm-inherited-config-reread-quarantine)" >&2
    else
      echo "CONFIG_REREAD: secondmate $ID: cleanup failed; pre-relaunch generations were force-cleared where possible (destination=$PROJ_ABS source=$FM_HOME)" >&2
    fi
  fi
fi

# This is the commit point: all endpoint and harness delivery that can reject
# the spawn has succeeded. Re-read and transition while holding the same
# per-task lock as metadata publication, then and only then report success.
if [ "$SPAWN_META_LOCK_HELD" != 1 ]; then
  SPAWN_META_LOCK=$(fm_meta_lock_path "$STATE/$ID.meta") || exit 1
  fm_lock_acquire_wait "$SPAWN_META_LOCK"
  SPAWN_META_LOCK_HELD=1
fi
SPAWN_DEFERRED_SIGNAL=
fm_diag_flow_step commit 2>/dev/null || :
if [ "$BACKLOG_TRANSITION" = 1 ]; then
  trap 'SPAWN_DEFERRED_SIGNAL=HUP' HUP
  trap 'SPAWN_DEFERRED_SIGNAL=INT' INT
  trap 'SPAWN_DEFERRED_SIGNAL=TERM' TERM
fi
SPAWN_BACKLOG_COMMIT_STATUS=0
# Both the commit and its preservation read-back run under this task's meta
# lock, so an unresponsive tasks-axi there would hold the lock - and every
# lifecycle operation waiting on it - open ended, with even the deferred
# signals parked in a trap. Bound each invocation
# (bin/fm-backlog-transition-lib.sh's fm_tasks_axi): a timed-out call
# fails through the ordinary error plumbing, and the interrupted exit path
# reports it as the reason the preservation could not be verified.
FM_TASKS_AXI_TIMEOUT=${FM_TASKS_AXI_TIMEOUT:-30}
if spawn_commit_backlog_transition; then
  SPAWN_FRESH_COMMIT_PENDING=0
else
  SPAWN_BACKLOG_COMMIT_STATUS=$?
  if spawn_commit_backlog_transition; then
    SPAWN_BACKLOG_COMMIT_STATUS=0
    SPAWN_FRESH_COMMIT_PENDING=0
  fi
fi
if [ "$SPAWN_BACKLOG_COMMIT_STATUS" -ne 0 ]; then
  if [ "$RELAUNCH" -eq 0 ]; then
    echo "error: task $ID's backlog integration failed or is unknown ($FM_BACKLOG_TRANSITION_ERROR)" >&2
    spawn_fresh_commit_rollback || true
  else
    echo "error: task $ID was republished but its backlog item could not be moved to In flight ($FM_BACKLOG_TRANSITION_ERROR); fix the backlog and re-run the relaunch" >&2
  fi
fi
trap - HUP INT TERM
if [ "$SPAWN_BACKLOG_COMMIT_STATUS" -ne 0 ]; then
  exit "$SPAWN_BACKLOG_COMMIT_STATUS"
fi
if [ -n "$SPAWN_DEFERRED_SIGNAL" ]; then
  case "$SPAWN_DEFERRED_SIGNAL" in
  HUP) SPAWN_DEFERRED_SIGNAL_STATUS=129 ;;
  INT) SPAWN_DEFERRED_SIGNAL_STATUS=130 ;;
  TERM) SPAWN_DEFERRED_SIGNAL_STATUS=143 ;;
  esac
  # Keep deferring further signals so the read-back below cannot itself be
  # killed halfway through verifying or correcting the preserved state.
  trap 'SPAWN_DEFERRED_SIGNAL=$SPAWN_DEFERRED_SIGNAL' HUP INT TERM
  # Deliberately unguarded against errexit: a failed verification still set
  # the honest attempted-preservation claim the exit below reports.
  spawn_report_preserved_state || true
  trap - HUP INT TERM
  echo "error: spawn of $ID was interrupted after launch delivery began; $SPAWN_PRESERVED_CLAIM" >&2
  exit "$SPAWN_DEFERRED_SIGNAL_STATUS"
fi
fm_lock_release "$SPAWN_META_LOCK"
SPAWN_META_LOCK_HELD=0

SPAWN_DELIVERY=
[ -z "$MODE" ] || SPAWN_DELIVERY=" mode=$MODE yolo=$YOLO"
SPAWN_ACCOUNT=
[ -z "$WORKER_ACCOUNT" ] || SPAWN_ACCOUNT=" account=$WORKER_ACCOUNT_DECLARED"
[ -z "$WORKER_ACCOUNT_PROVIDER" ] || SPAWN_ACCOUNT="$SPAWN_ACCOUNT account_provider=$WORKER_ACCOUNT_PROVIDER"
# Opt-in fleet activity ledger (docs/fleet-ledger.md); off costs one file test.
[ ! -e "$CONFIG/fleet-ledger" ] || [ "$RELAUNCH" -eq 1 ] || FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG "$SCRIPT_DIR/fm-fleet-ledger.sh" dispatched "$ID" "$KIND" "${PROJ_ABS##*/}" "$HARNESS" "$MODEL" || true
# Opt-in Herdr project groups (docs/herdr-backend.md "Project groups") tag the
# new endpoint now rather than at the next watcher poll; off costs one file test.
# Pilot units record each launch, escalations included, in the per-unit ledger.
pilot_launch_kind=fresh
[ "$RELAUNCH" -eq 0 ] || pilot_launch_kind=relaunch
[ -z "$DISPATCH_ARM" ] || FM_HOME=$FM_HOME FM_CONFIG_OVERRIDE=$CONFIG FM_DATA_OVERRIDE=$DATA python3 -I "$SCRIPT_DIR/fm-pilot.py" record-launch "$ID" \
  --harness "$HARNESS" --model "${MODEL:-default}" --effort "${EFFORT:-default}" \
  --category "$(sed -n 's/^Dispatch category: //p' "$DATA/$ID/brief.md" 2>/dev/null | head -n 1)" \
  --launch-kind "$pilot_launch_kind" ${pilot_verdict:+--pace "$pilot_verdict"} || true
[ ! -e "$CONFIG/herdr-project-groups" ] || [ "$BACKEND" != herdr ] || FM_HOME=$FM_HOME FM_STATE_OVERRIDE=$STATE FM_CONFIG_OVERRIDE=$CONFIG "$SCRIPT_DIR/fm-herdr-groups.sh" sync "$ID" || true
echo "spawned $ID harness=$HARNESS kind=$KIND$SPAWN_DELIVERY window=$META_WINDOW worktree=$WT$SPAWN_ACCOUNT"
