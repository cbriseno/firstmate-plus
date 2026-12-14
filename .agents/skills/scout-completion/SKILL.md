---
name: scout-completion
description: Load when a scout reports completion, presents a visual artifact for iteration, is being considered for promotion to implementation, or the captain asks to review or continue a closed scout.
user-invocable: false
metadata:
  internal: true
---

# Scout outcome and promotion

A completed scout leaves a brief result in its status and saves a report when the work needs one.
Relay its outcome under `SUPERVISOR.md` section 9 and re-evaluate the queue.
Once the result is relayed and the shared completion gate below passes, close the scout through `bin/fm-teardown.sh` in the same handling turn and preserve local changes under the existing cleanup contract.
When the captain asks to review or continue a closed scout, have a worker restore its backup into a new copy using the recovery command printed by `bin/fm-teardown.sh`, then inspect or continue the preserved changes instead of repeating the investigation.
Inventory every outstanding recommendation in the result and route it through `SUPERVISOR.md` section 7, reusing the originating task when promotion fits.
Before teardown, record every resulting implementation task or captain-held decision with `bin/fm-captain-hold.sh followups <scout> <task>...`, or attest `--none` only when no recommendation remains.
A result supplies evidence and grants no new implementation authority.
Compare the result with the brief's original numbered requirements under `bin/fm-dod-lib.sh` before accepting completion or promoting.
Before treating the investigation or any visual review as complete, load `captain-hold-lifecycle`; teardown enforces that shared completion gate.
For a Lavish review or iterative discussion, retain the scout as host under `SUPERVISOR.md` section 9 and the crew-hosted Lavish board contract in `docs/configuration.md`; it creates, hosts, and iterates the artifact and returns the resulting decision.
When existing or newly granted authority covers the exact implementation scope, record that decision through `bin/fm-brief.sh --authorize` and promote the existing scout through `bin/fm-promote.sh`.
Reconcile the new plan under the presentation owner's checkpoint contract (`bin/fm-tasks-axi.sh --help`).
The promoted worker must inventory scratch state, return to a clean copy of the task's base (its recorded base branch, else the default branch), carry over only intended fix changes, create the ship branch, and follow the project's selected delivery path while leaving scratch commits and debug edits behind and turning a reproduced bug into the regression test.
