# Upgrading existing homes

Pulling code does not authorize data migrations.
The primary checks these notes at locked session startup and after `/updatefirstmate`, offers pending actions once through a captain hold, and applies them only after acceptance.
A manual `git pull` is covered by the next session start; run `FM_HOME=/absolute/home bash bin/fm-upgrade.sh check` to check immediately.
The command's header and help own detection, per-home records and application.

## December update for existing installations

This update includes worker handoff and parked-work recovery, shorter Codex wake prompts, per-host admission for tests, and a smaller work view for routine dispatch.
A worker can resume after a handoff without treating an old decision as a new answer.
A remote suite uses capacity on its execution host, and a local fallback still waits for local capacity.
The new launch settings and factory defaults are documented below.
Review the [upgrade steps](#updating-an-existing-checkout) before restarting a primary from a November installation.

If you use the optional Firstmate Extensions relay, update Firstmate Plus first.
The new launcher checks the outgoing primary's ownership before opening a pane.
Verify that `bash bin/fm-lock.sh transfer --help` lists `--check-owner` before updating Extensions.
Keep the original handoff information if a relay is already in progress.
See [Extensions runtime checks](docs/configuration.md#firstmate-extensions-runtime-checks) for how the configured checkout updates an existing installation.

Automatic secondmate recovery preserves the recorded model and effort when the harness stays the same and no replacement is configured.
The primary can now distinguish checkable job waits from questions about the main branch.
The optional [local dispatcher](bin/fm-dispatch-local.py) requires a separate home and explicit task registration. Updating an existing installation leaves it inactive.

Primary setup preserves existing Codex approval and sandbox settings and leaves absent permission keys to the installed client.
A Claude primary uses its client's permissions unless you supply a launch option or set `config/claude-permission-mode`.
Review existing local permission choices on a managed computer before starting a primary or delegating to a worker.
The [worker permission settings](docs/configuration.md#claude-permission-mode-configclaude-permission-mode) remain separate from this upgrade.

Managed macOS verification is still in progress.
The Bash 3.2 compatibility checks cover selected paths on Linux.
After updating, check the installed tools and launch the primary in the same home.
Start with one small supervised request and verify its output before leaving a larger queue unattended.
Keep any unrelated pauses in place.
Older test clients can still use the earlier admission protocol.
Retain the existing lock files and let active jobs finish before upgrading another sender.

## Updating an existing checkout

1. Save any pending work and end the primary session through its normal close procedure.
2. In the Firstmate checkout, with a clean working tree on the branch that follows your distributor's `main`, run:

   ```sh
   git pull --ff-only origin main
   ```

   If Git reports a divergence, preserve your local changes and resolve it before proceeding.
3. From the same checkout, run the read-only doctor using the existing home's configuration:

   ```sh
   FM_HOME="${FM_HOME:-$PWD}" bash bin/fm-doctor.sh
   ```

   If your operational home is separate from the checkout and `FM_HOME` is unset, use its absolute path for `FM_HOME`.
   On a managed Mac, run `bash bin/fm-doctor.sh --tools` for the tool inventory, including which tools are required and which features need an optional tool.
4. Run `bash bin/fm-primary-effort.sh "${FM_HOME:-$PWD}" "$PWD"` to prepare the primary's project-local launch settings.
   For Codex or Claude, start the primary again in the same home through `bash bin/fm-primary-launch.sh` with the harness name and its usual CLI arguments.
   See [managed harness context](docs/configuration.md#managed-harness-context) for model selection and supported limits.
   For a home with a legacy Codex binding, follow the [native Stop upgrade procedure](docs/configuration.md#codex-native-supervision) when reopening the primary.
5. Review any upgrade actions offered at startup and the standing-grants notice below if it appears.
   If the native rule file action runs, restart the primary again as that entry directs.

## Configuration and migration in this update

Keep the existing home and its `config/`, `data/`, and `state/` directories when you pull.
Your backend selection and task records carry forward from that home.
The restarted primary loads `SUPERVISOR.md` through the home's native instruction files and gives new workers their own contract from `worker/AGENTS.md`.
If startup offers [the native rule file migration](#native-rule-files---2026-11-18), the primary applies it after approval, restarts, and migrates the existing notes using the steps in that entry.
Homes that already applied it can proceed with their updated supervisor.
The supervisor now tracks acknowledged wake notices individually and respects the general pause and each worker's declared wait when deciding whether to start or resume work.

The overseer role was removed from Firstmate.
The [overseer retirement entry](#overseer-retirement---2026-12-06) is offered only to homes that still have `config/overseer`.
If you accept, the primary closes any overseer session and watch left by an earlier version, and the entry then deletes `config/overseer`.
Nothing is closed or deleted without the operator's approval.
Older homes also see any pending Deck history, alias, or standing-grant steps documented below.
The primary previews or offers the applicable steps and records each successful migration in that home.

## Client instructions for the next package

Before reporting an error, check the installed version and the received package changelog. Do not report an already reported error whose fix was pulled; if it persists after updating, include the version, a fresh reproduction, and a link to the prior report.

Existing briefs and steering records can be used in their current phase.
Before promoting a scout, record the implementation decision using `bin/fm-brief.sh --authorize` and pass its ID to `bin/fm-promote.sh`.

On each machine, the client primary reviews with the user which extensions to integrate and activate: context handoff, Lavish (record installed and compared versions), and local tools such as Diffity. Record what is installed, active, or pending and verify a small use of each selected integration. Do not assume the package activates everything or that another machine’s preferences apply.

For Lavish, install or upgrade the `cbriseno/lavish-axi` copy instead of `npm install -g lavish-axi`, even when the same version number is already installed: `git clone --depth 1 https://github.com/cbriseno/lavish-axi "${TMPDIR:-/tmp}/lavish-axi-src" && (cd "${TMPDIR:-/tmp}/lavish-axi-src" && npm install && npm pack) && npm install -g "${TMPDIR:-/tmp}"/lavish-axi-src/lavish-axi-*.tgz && lavish-axi setup hooks`.
That copy opens a board once without a false other-tab warning and shows the replying agent's model, reasoning, harness, chat, pane, project and task.
After installing it, stop the shared Lavish server with `lavish-axi stop` while no review is open, so the next board starts the new version.

## Standing grants

For each existing home, the primary transcribes the captain's permanent authorizations once from `data/captain.md`, `data/captain-shared.md`, and the operator's global instructions into `data/standing-grants.json`.
Use the exact captain quotation and its original file and line as `source`, the exact action class as `action`, the grant date as `granted`, and the exclusions as `limits`; include `scope` only for a project-specific grant.
The versioned format starts with `{"version": 1, "grants": [], "migration": "pending"}`; each entry is an object with those fields.
Keep existing entries and their citations when updating; do not invent an authorization from a general preference.
After transcribing all existing grants for the home, run `python3 bin/fm-standing-grants.py migrated "${FM_DATA_OVERRIDE:-$FM_HOME/data}/standing-grants.json"`; startup repeats the instruction until this step succeeds.
`bash bin/fm-doctor.sh` reports the number of grants.
For future answers, `fm-captain-hold.sh answer --standing` records the action and the captain's exact answer immediately; Use `--scope` for a project-specific grant and `--limits` for exclusions.
For an older open call that predates recorded actions, also pass `--action` with the exact class.

## Manual procedure

1. Read each dated entry below and compare its id with the home's applied ids.
2. Ask once whether to apply the pending actions, recording the question with `bin/fm-captain-hold.sh`.
3. After acceptance, run each entry's command with that home's `FM_HOME`, resolve any reported work, and record its id only after success.

## v11b - 2026-11-10

Action: Migrate historical Deck results and explicit projects.

Historical reports and project declarations need the v11b migration to appear correctly in Deck.
Preview with `FM_HOME=/absolute/home bash bin/fm-migrate-v11b.sh --plan`.
After acceptance, apply the mechanical migration with the command below.
If it reports unresolved requests or projects, a worker follows the [v11b procedure](docs/configuration.md#v11b-migration), preserving documentary evidence and existing review marks, then reruns the upgrade command.
An unresolved migration remains pending without another automatic question.
The migration's help describes backups and rollback.

Command: `bash bin/fm-migrate-v11b.sh --apply`

## deck-event-publication - 2026-11-10

Locked session startup now creates `config/fleet-ledger` before publishing fleet events.
Existing homes receive this automatically; there is no separate activation to approve or mark applied.
If Deck was already running before that startup, restart it using its normal launch command so it reads the enabled journal.
See [fleet event publication](docs/fleet-ledger.md).

## deck-short-aliases - 2026-11-11

Action: Activate persistent short aliases for Deck in each existing home.

Prepare a separate private seed for each authorized home before applying this entry.
Use the seed format and activation rules in the header/help of `bin/fm-tasks-axi.sh` (`work aliases-init`).
Keep any approved historical aliases in the seed; for a home without historical assignments to import, prepare an empty seed:

```sh
FM_HOME=/absolute/home python3 - <<'PYSEED'
import json, os
from pathlib import Path
home = Path(os.environ['FM_HOME']).resolve()
seed = home / 'data/upgrades/deck-short-aliases-seed.json'
seed.parent.mkdir(parents=True, exist_ok=True)
with seed.open('x', encoding='utf-8') as stream:
    json.dump({'schema': 'fm-work-alias-seed.v1', 'home': str(home), 'entries': []}, stream)
PYSEED
```

If the seed already exists, review and reuse it.
After acceptance, apply this entry with the same home's `FM_HOME`; existing alias assignments and reservations are preserved.
Verify with `FM_HOME=/absolute/home bash bin/fm-tasks-axi.sh work snapshot`: `aliases.state` must be `active`, and projected projects, subprojects and tasks must have aliases.
Repeat for each authorized home; a snapshot or code update alone does not activate aliases.

Command: `bash -c 'exec bash bin/fm-tasks-axi.sh work aliases-init --map "$FM_HOME/data/upgrades/deck-short-aliases-seed.json" --request-id deck-short-aliases-20261111'`

## native-rule-files - 2026-11-18

Action: Load the supervisor contract natively and migrate this installation's rule notes to the files each audience loads.

The supervisor contract moved from `AGENTS.md` to `SUPERVISOR.md`, and task workers now receive `worker/AGENTS.md` at launch.
The command writes the home's untracked loaders, `CLAUDE.local.md` and `AGENTS.override.md`; restart the primary afterwards so it loads them.
Then the primary, or a worker it dispatches, migrates the installation's existing notes once:

1. Back up `data/captain.md` and `data/captain-shared.md`, and append each rule it moves, verbatim, to `data/memory-archive.md`.
2. Classify each rule by who must follow it: every agent, only this home's supervisor, Firstmate task workers, one project's agents, or a program's behavior.
3. Move every-agent rules into the operator's global instruction file (`~/.claude/CLAUDE.md`), and make `~/.codex/AGENTS.md` a symbolic link to it after backing up the old copy.
4. Leave supervisor-only rules in `data/captain.md` and `data/captain-shared.md`; route worker, project, and program rules as `SUPERVISOR.md` section 6 says.
5. Show the operator the classification table once, through a captain hold, and apply the corrections the operator gives.
6. Start one minimal Claude and one minimal Codex session in a project and confirm each cites a moved every-agent rule without being told.

From then on, `SUPERVISOR.md` section 6 writes every new rule straight to its audience's file, so the notes do not refill.

Command: `bash bin/fm-home-instructions.sh .`

## overseer-retirement - 2026-12-06

Action: Retire the overseer: close its session and watch, then delete config/overseer.

The overseer role and its scripts were removed from Firstmate, so an overseer session or watch started by an earlier version must not keep running.
Only a home that still has `config/overseer` is offered this entry.
After acceptance and before running apply, the primary does the following from the installation root with its `FM_HOME`:

1. If `state/overseer/session` exists, read its one line, `<backend> <target>`, and close that session: run `tmux kill-pane -t <target>` for tmux, or close that pane in Herdr.
2. List leftover overseer processes with `ps -axo pid=,command= | grep -E '[f]m-overseer(-watch)?\.sh|[f]m-overseer-arm\.py'`, confirm each one runs from this installation's checkout, and stop it with `kill <pid>`.
3. Show the operator the result.
   The overseer's own directory, `state/overseer/` and `state/overseer-start.log` are no longer read; the operator decides whether to keep or delete them.

The command then deletes `config/overseer`.
If the operator declines, nothing changes and the offer is not repeated.

If-exists: config/overseer
Command: `bash -c 'rm -f -- "$FM_HOME/config/overseer"'`
