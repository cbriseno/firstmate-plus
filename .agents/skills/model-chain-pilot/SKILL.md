---
name: model-chain-pilot
description: >-
  Load before scaffolding, classifying, dispatching, escalating, reviewing, accepting or reporting a worker unit while config/crew-dispatch.json declares a pilot block.
user-invocable: false
metadata:
  internal: true
---

# model-chain-pilot

This skill owns when firstmate runs each step of the model-chain A/B pilot.
`docs/configuration.md` "Model-chain pilot" owns the configuration keys, and `bin/fm-pilot.py`'s header owns the commands, the escalation chain, the reviewer rule and the governor verdicts.
Every command below reads the home's `config/crew-dispatch.json` and writes the ledger under `data/pilot/`.

## 1. Plan before dispatch

Turn each non-trivial request into acceptance criteria, failing tests and independent units with disjoint files or fixed contracts, through the ordinary planning route (`firstmate-planning`).
Give every unit a class and its own worker; there is no separate tester worker, and integration stays deterministic (rebase, gates, merge).
A unit whose tests are verified red, with a file list and a done criterion, is `scoped`; everything else keeps its ordinary class.
`hard` in the treatment arm covers only locks, the delivery path, authority or approvals, the watcher state machine, security boundaries, and diagnosis without a reproduction.

## 2. Scaffold and launch

- Scaffold every unit with `bin/fm-brief.sh <id> ... --arm auto`, adding `--pilot-work self-repair` when the unit repairs Firstmate itself rather than advancing a plan point; the ledger alternates the arms and the brief records the one it assigned.
- Classify against the arm's effective matrix (`bin/fm-pilot.py matrix --arm <arm>`), never against the raw file: the treatment arm has `scoped` and the narrowed `hard`, the control arm does not.
- For a `scoped` unit fill `## Failing tests`, `## Files` and `## Done criterion` from the reviewed plan; `fm-spawn.sh` refuses the unit otherwise.
- Spawn as usual. A pace deferral (exit 75) leaves the unit queued with its profile; never split the unit to fit the budget, and never override the deferral to keep the captain's floor.

## 3. Escalate a failed scoped unit

When a scoped worker reports `failed` with its tests still red, save the failure output to a file and run `bin/fm-pilot.py escalate <id> --failure-log <file> --tried '<one line>'`.
Run the `relaunch:` line it prints; that is a fresh session seeded only with the escalation note.
Exit 3 means the chain is exhausted: re-plan the unit or reclassify it, and tell the captain when the plan itself was wrong.

## 4. Review once, by another model

For every code-changing unit, run `bin/fm-pilot.py reviewer <id>` and dispatch one fresh review task with that profile.
Verify each single-source finding with a test instead of dropping it, and cap the review at two rounds.
Record each round with `bin/fm-pilot.py review <id> --round N ...`, linking the review task so its usage counts toward the unit.

## 5. Close and report

- Record `bin/fm-pilot.py event <id> rework` whenever review or the captain sends the unit back, `accept` when it lands, and `defect` when an escaped defect is fixed or the unit reopened within seven days.
- When the captain asks for pilot results, show `bin/fm-pilot.py report` as is: its decision lines apply the pre-registered rules, and changing a class, tier or review policy from them remains the captain's decision.
