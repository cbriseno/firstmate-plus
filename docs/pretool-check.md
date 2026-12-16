# Single PreToolUse review

`bin/fm-pretool-check.sh` is the one PreToolUse hook Claude and Codex run for Bash, `apply_patch` and the file tools.
It replaces three separate hooks per action: the [watcher-arm seatbelt](arm-pretool-check.md), the [cd-guard](cd-guard.md) and the [primary write guard](primary-write-guard.md).
Those three scripts and their classifiers are unchanged and remain the sole owners of every decision and of the deny output; this entry only decides which of them an action can reach.

## Why

Every worker action paid for three hooks, each starting a shell and most starting `jq`, `git` and Node, about 0.9 s p50 per action on a loaded host and about 1,000 actions per hour.
Almost all of those actions touch nothing protected.
The measured per-hook `hook.run` p50 before this change was 465 ms (arm), 341 ms (cd) and 555 ms (write) for workers.

## Flow

1. Read the payload once with shell builtins.
2. Decode `tool_name` and, for Bash, `command`. The shell handles short inputs. Above 1,024 characters an isolated Python reader decodes the whole event once. The shared prefilters remove quotes and join lines in a single pass for long commands. The checks still receive the original payload. If the reader is unavailable or the event is ambiguous, run all applicable checks. This also preserves the fallback for Unicode escapes and oversized commands.
3. Decide the home scope without starting git: a plain `.git` file naming a `/worktrees/` gitdir, with no `.fm-secondmate-home` marker, is a linked task worktree, where the cd and write seatbelts are inert by their own contract. The arm seatbelt has no home scope.
4. Apply the strict-superset prefilters in `bin/fm-pretool-prefilter-lib.sh` (the same ones the three scripts use, now shared) and run only the seatbelts whose prefilter matches, in the order arm, cd, write.
5. The first seatbelt that denies (exit 2) ends the hook with its own stderr and stdout unchanged.

| Action | Before | Now |
| --- | --- | --- |
| Worker, `ls`, any file tool | 3 hooks | 1 hook, no seatbelt process |
| Worker, command naming the watcher | 3 hooks | arm seatbelt only |
| Primary, command with no `cd`, redirect or write-shaped word | 3 hooks | 1 hook, no seatbelt process |
| Primary, `cd x` | 3 hooks | cd seatbelt |
| Primary, file tool | 3 hooks | write seatbelt |

## Diagnostics

The entry records one `hook.run` named `pretool` per action (`bin/fm-diag.sh`). The seatbelts it runs record nothing, so the entry's time covers them.
The acceptance measure is the `pretool` p50 in `hook.run`, taken per role.
Use the event and outcome alongside the exit code. A `policy-denied`
PreToolUse result and a Stop `continuation` can both return 2. The
asynchronous `stop-autoarm` handler reports its wall time separately from
blocking latency. `native-wake` identifies an intentional handoff to the
primary. `recovery` identifies a supervision failure that needs attention.

For a Codex worker, `hook.observer` reports whether the bound client made
a native result stream available. `subscribed` means later synchronous
completions can be attributed. `local-no-stream` means this client did
not provide a stream to Firstmate. `no-eligible-hooks` means the observed
inventory yielded no attributable synchronous commands. An absent result
proves neither success nor a timeout. Keep the configured deadline and
the native outcome with the elapsed time when investigating a failure.

When the lock owner's wake path runs, one `pretool.wake` event with the same `run` attributes its `wake-context` stage to ownership and reading the watcher records.
The entry's header owns its fields.
The hook captures timings before submitting them to a background reporter with a five-second deadline and a one-second termination grace.
Only one reporter per operating-system user runs across homes, and calls that find its slot busy drop their diagnostic sample.
The reporter has separate standard streams, so a failing or stalled diagnostic sink cannot hold the tool response.

## Registration

`.claude/settings.json` registers it once for `Bash` and once for the file tools, with `--claude`.
`.codex/hooks.json` registers it once for `^(Bash|apply_patch)$` through the same anchored wrapper the three Codex hooks used.
On a Bash call by the primary that owns the home lock, it reads the watcher's short-lived reminder for the current turn.
The watcher checks whether main has an unclaimed wake and measures relay thresholds from the prompt's transcript reference.
The drain remains responsible for revalidating eligibility and acknowledging rows.
The primary uses the ordinary drain and acknowledgement commands to handle the notice during its current turn.
Grok, Cursor, OpenCode and Pi keep calling the individual scripts, which still work on their own.

## Validation

`tests/fm-pretool-check.test.sh` covers seatbelt routing and deny pass-through, wake-path attribution, reporter saturation and recovery, one real end-to-end deny per seatbelt kind, and the registrations.
It uses only Bash 3.2 constructs and no GNU tools, so it behaves the same on macOS.
