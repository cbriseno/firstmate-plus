# Setting owners

Read the owner of the preference before explaining a detailed choice or forming an edit.
Use the checkout paths below, resolving relative links from this file.

| Preference | What it controls | Owner |
| --- | --- | --- |
| `crew-dispatch.json` | Rules and profiles used to select a worker for a task | [Crew dispatch profiles](../../../docs/configuration.md#crew-dispatch-profiles-configcrew-dispatchjson) |
| `crew-harness` | The static harness choice for workers | [Worker harness](../../../docs/configuration.md#choose-the-worker-harness) and [harness resolver](../../../bin/fm-harness.sh) |
| `codex-context-windows.json` | Context window size by Codex model | [Worker launch](../../../bin/fm-spawn.sh) |
| `relay-lite.json` | Primary and worker session handoff thresholds | [Codex native supervision](../../../docs/configuration.md#codex-native-supervision) and [worker relay](../../../bin/fm-worker-relay.py) |
| `lane-capacity`, `lane-capacity-policy` | Machine capacity and the resource limits for starting work | [Lane capacity](../../../docs/configuration.md#lane-capacity-configlane-capacity) |
| `auto-land` | Automatic integration of approved local work | [Automatic local landing](../../../docs/configuration.md#automatic-local-landing-configauto-land) |
| `planning-mode` | The planning workflow Firstmate uses | The installed `firstmate-planning` skill |
| `codex-primary-action-repeat-seconds` | Minimum spacing between repeated overdue primary-action reminders on Codex | [Obligation reminders](../../../docs/configuration.md#unresolved-obligation-reminders-configobligation-seconds) |
| `primary-effort` | Reasoning effort used when starting the primary | [Primary launch settings](../../../bin/fm-primary-effort.sh) |
| `status-archive` | Retention of task status logs after teardown | [Task status archive](../../../docs/configuration.md#task-status-archive-configstatus-archive) |
| `cleanup-temp-patterns` | Additional names eligible for cleaning in the temporary directory | [Disk cleanup](../../../docs/configuration.md#disk-cleanup-configcleanup-temp-patterns) |
| `language` | The chat language for this installation | [Captain language](../../../docs/configuration.md#captain-language-configlanguage) |
