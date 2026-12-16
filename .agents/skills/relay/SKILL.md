---
name: relay
description: >-
  Relays the Firstmate primary to a fresh Claude or Codex session. Use at once when the captain asks for a
  relay or handoff in any language, when a hook says the context crossed the relay threshold, or when the
  captain asks to see or change the relay threshold.
---

# Relay

The captain's request, or the threshold message, is the whole authorization: do not ask, do not offer options, do not wait.
The relay needs the optional Firstmate Extensions runtime (see the README) and a Herdr pane.

A Codex primary is relayed by its own Stop when a turn ends past its threshold, so a threshold message there only asks you to end the turn.
Follow the steps below for a relay the captain requests, or for a Claude primary.

1. Run the `stow` skill (Claude: `/stow`; Codex: `$stow`) and finish it.
2. From this Firstmate home, run
   `"${XDG_DATA_HOME:-$HOME/.local/share}/firstmate-extensions/runtime/context-relay-lite/relay" --launch "$PWD" <harness> <model> <effort>`
   as an ordinary command of this session with a 15-minute tool timeout, never detached with `&`, `nohup` or `setsid`: the lock passes only to a launcher inside this session's own process tree.
   A harness that moves a long command to the background (a Claude primary keeps foreground commands to 5 seconds) notifies you when it exits; wait for that notice rather than polling it with a loop.
   Run the launcher directly, without a pipeline, output filters or a trailing command. Keep its exit status. An exit from a formatter says nothing about the relay.
   While you hold the session lock, keep handling pending input. A pane opening, a started marker or a previous close log cannot confirm a handoff.
   - A threshold relay, or a request that names no target: use your own harness (`claude` or `codex`) and the model in this home's `config/primary-model` if present, falling back to your current model otherwise.
     Pass `configured` as the effort so the relay reads this home's `config/primary-effort`.
   - A request that names a target (for example "relay to codex terra 6.1 low" or "relay to claude sonnet 5.5 low"): exactly that harness, with full ids such as `gpt-6.1-terra` or `claude-sonnet-5-5`.
     When the harness changes and no model or effort is named, pass `-` for each to keep that harness's default.
   It opens one sibling Herdr pane, starts the requested harness, waits for the successor's first command and hands the session lock over by itself. The first start mark identifies the successor.

When the unfiltered launcher confirms transfer to this successor and exits 0, stop immediately. Run no more commands and send no notice. The successor still has to complete startup, reach its first verified Stop and acknowledge pending wakes before retirement.

If the exit was lost or filtered, consult the current attempt with the same relay executable and `--status "$PWD" START_FILE`. Match the exact start file and pane. If the lock already transferred, stop. Otherwise keep handling your own notices and use the recorded watch command. A blocked launch exits 1. A pending status check exits 75. Only a matching, fully verified retirement returns 0 from the status check.

If it exits with status 1, you are still the primary. Keep working on this SAME successor; never launch another relay or close your pane based only on Herdr status.

1. Read the printed successor screen and its `--watch` command. Read the pane again after each response; the screen, rather than a fixed key sequence, determines which option to select.
2. Answer startup dialogs under the captain's standing approval: trust this home and hooks from this machine or Firstmate, skip updates, permit the displayed relay startup command, and continue in auto mode. Use `herdr pane send-keys <new-pane> ...`, checking the highlighted choice with `herdr pane read` before Enter. Preserve the requested model/effort if a model picker appears. Do not approve unrelated commands.
3. Run the exact printed `--watch` command for the same successor, including the release receipt when the relay requests it. The successor writes its start mark before waiting for the lock. Follow the relay through lock transfer, startup acknowledgement and verified closure.
4. For login or credentials, or if startup is still blocked after 60 seconds in total, keep this primary open. Send one notice with `python3 bin/fm-notify.py --home "$PWD" --event relay-blocked --text "<blocking-screen-summary>"`, which does nothing unless `config/notification-command.json` is configured, then report the exact blocker. Do not enter credentials or stop monitoring the successor; after the screen changes, inspect it and resume the same `--watch` command.

Read this home's `config/relay-lite.json` to report or change a primary threshold. Use `thresholds.primary.<harness>` and any override for the measured model. The first enabled token or percentage limit reached requests the relay. Codex reports its effective window in the session. The top-level `threshold_tokens` supplies the fallback when the primary has no explicit token limit. Change only the requested role and harness.
