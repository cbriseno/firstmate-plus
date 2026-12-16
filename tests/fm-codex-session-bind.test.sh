#!/usr/bin/env bash
set -euo pipefail

ROOT=$(python3 -c 'from pathlib import Path; import sys; print(Path(sys.argv[1]).resolve().parent.parent)' "${BASH_SOURCE[0]}")
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/fm-codex-session-bind.XXXXXX") || exit 1
trap 'rm -rf -- "$TMP_ROOT"' EXIT

home="$TMP_ROOT/home"
state="$home/state"
data="$home/data"
workspace="$TMP_ROOT/workspace"
codex_home="$TMP_ROOT/codex"
fakebin="$TMP_ROOT/bin"
task=bind-proof
gen=current-gen
session=11111111-2222-3333-4444-555555555555
rollout="$codex_home/sessions/2026/11/11/rollout-test-$session.jsonl"
mkdir -p "$state" "$data/$task" "$workspace" "$codex_home/sessions/2026/11/11" "$fakebin"

cat > "$state/$task.meta" <<EOF
harness=codex
model=test-model
effort=low
spawned_at=2026-11-11T11:00:00Z
busy_gen=$gen
sessions_file=$data/$task/sessions.jsonl
EOF
printf '{"type":"session_meta","payload":{"id":"%s","cli_version":"0.169.0","source":"cli","cwd":"%s"}}\n' \
  "$session" "$workspace" > "$rollout"
cat > "$fakebin/lsof" <<EOF
#!/usr/bin/env bash
printf 'p%s\nn%s\n' "\${3#-p}" '$rollout'
EOF
chmod +x "$fakebin/lsof"

PATH="$fakebin:$PATH" CODEX_HOME="$codex_home" python3 "$ROOT/bin/fm-codex-activity.py" \
  bind-session "$state" "$task" "$gen" "$workspace" "$$"
python3 - "$data/$task/sessions.jsonl" "$rollout" <<'PY'
import json
import sys
rows = [json.loads(line) for line in open(sys.argv[1], encoding='utf-8')]
assert len(rows) == 1 and rows[0]['session'] == sys.argv[2], rows
PY

printf 'ok - Codex rollout binding records the current task session through the launch interface\n'

# The completed CLI callback also repairs an unbound session. This path does
# not depend on process ownership sampling, which is unavailable on macOS.
printf '%s\n' "$gen" > "$state/$task.busy-gen"
CODEX_HOME="$codex_home" python3 - "$ROOT/bin/fm-codex-activity.py" "$state" "$task" "$gen" "$workspace" "$rollout" "$data/$task/sessions.jsonl" <<'PYCLI'
import json, subprocess, sys
from pathlib import Path
activity, state, task, gen, workspace, rollout, index = sys.argv[1:]
index = Path(index)
records = [json.loads(line) for line in index.read_text().splitlines()]
records[-1]['session'] = None
records[-1]['reason'] = 'awaiting-transcript'
index.write_text(''.join(json.dumps(row) + '\n' for row in records))
session = json.loads(Path(rollout).read_text().splitlines()[0])['payload']['id']
payload = {'type': 'agent-turn-complete', 'thread-id': session}
subprocess.run([sys.executable, activity, 'notify-cli', state, task, gen, workspace,
                json.dumps([sys.executable, '-c', 'pass']), json.dumps(payload)], check=True)
assert json.loads(index.read_text().splitlines()[-1])['session'] == rollout
PYCLI
printf 'ok - completed CLI callback binds its verified session without process sampling\n'

# Registration is capability-based on newer versions; an unavailable API must
# keep the original writable CLI invocation.
mkdir -p "$workspace/.claude/skills"
printf 'Follow the repository convention.\n' > "$workspace/CLAUDE.md"
cat > "$fakebin/codex" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then printf 'codex-cli 0.167.0\n'; exit 0; fi
if [ "$*" = 'features list' ]; then
  [ -z "${FM_TEST_PROBE_LOG:-}" ] || printf 'probe\n' >> "$FM_TEST_PROBE_LOG"
  case "${FM_TEST_CODEX_DESCRIPTIONS:-}" in
    unavailable) exit 2 ;;
    malformed) printf '%s\n' 'omit_skill_descriptions not available' 'other_omit_skill_descriptions stable true'; exit 0 ;;
  esac
  if [ "${FM_TEST_CODEX_DESCRIPTIONS:-}" = omit ]; then
    printf '%s\n' 'omit_skill_descriptions stable true'
  fi
  exit 0
fi
if [ "${1:-}" = app-server ]; then
  if [ "${2:-}" != proxy ]; then
    printf '%s\n' "$@" > "$FM_TEST_CODEX_SERVER_ARGS"
  fi
  exit 64
fi
printf '%s\n' "$@" > "$FM_TEST_CODEX_ARGS"
printf 'editable\n' > "$FM_TEST_CODEX_RESULT"
SH
chmod +x "$fakebin/codex"
PATH="$fakebin:$PATH" CODEX_HOME="$codex_home" FM_TEST_CODEX_ARGS="$TMP_ROOT/args" \
  FM_TEST_CODEX_SERVER_ARGS="$TMP_ROOT/server-args" FM_TEST_CODEX_RESULT="$workspace/result" python3 "$ROOT/bin/fm-codex-activity.py" \
  launch "$state" "$task" "$gen" "$workspace" "$fakebin/codex" --approve-for-me 'original task' \
  > "$TMP_ROOT/fallback.log" 2>&1
printf '%s\n' -c 'project_doc_fallback_filenames=["CLAUDE.md"]' --approve-for-me 'original task' > "$TMP_ROOT/expected-args"
[ "$(head -n 1 "$TMP_ROOT/server-args")" = app-server ]
cmp "$TMP_ROOT/expected-args" "$TMP_ROOT/args"
[ "$(cat "$workspace/result")" = editable ]
grep -Fq 'Codex private worker initialization unavailable (' "$TMP_ROOT/fallback.log"
grep -Fq 'continuing with the configured approval.' "$TMP_ROOT/fallback.log"
printf 'ok - newer Codex attempts native registration; unavailable API retains editable configured launch\n'

PATH="$fakebin:$PATH" CODEX_HOME="$codex_home" FM_TEST_CODEX_ARGS="$TMP_ROOT/args" \
  FM_TEST_CODEX_DESCRIPTIONS=omit FM_TEST_CODEX_SERVER_ARGS="$TMP_ROOT/server-args" \
  FM_TEST_CODEX_RESULT="$workspace/result" python3 "$ROOT/bin/fm-codex-activity.py" \
  launch "$state" "$task" "$gen" "$workspace" "$fakebin/codex" --approve-for-me 'original task' \
  > "$TMP_ROOT/fallback.log" 2>&1
for args in "$TMP_ROOT/server-args" "$TMP_ROOT/args"; do
  grep -Fxq 'features.omit_skill_descriptions=false' "$args" || {
    printf 'not ok - native skill description override missing from %s\n' "${args##*/}" >&2
    exit 1
  }
done
grep -Fxq -- '--approve-for-me' "$TMP_ROOT/args"
printf 'ok - the native server and editable CLI both disclose skill descriptions on capable Codex versions\n'

# The tests above exercise an unavailable API. A successful private server
# must receive the overrides. Connected exec rejects both keys. The TUI
# needs the skill flag as well when it supplies other feature settings.
CODEX_HOME="$codex_home" python3 -IB - "$ROOT/bin" "$state" "$workspace" "$session" <<'PYROUTES'
from pathlib import Path
from unittest.mock import Mock
import runpy
import sys

bin_dir, state, workspace, session = sys.argv[1:]
sys.path.insert(0, bin_dir)
launch = runpy.run_path(str(Path(bin_dir) / "fm-codex-activity.py"))["launch"]
servers, clients = [], []
def serve(command, **kwargs):
    servers.append(command)
    Path(command[-1].removeprefix("unix://")).touch()
    return Mock(pid=12345, poll=lambda: None)

rpc = Mock()
rpc.request.return_value = {"data": [], "nextCursor": None}
launch.__globals__.update(
    subprocess=Mock(Popen=serve, call=lambda args: clients.append(args) or 0,
                    check_output=lambda *args, **kwargs: "omit_skill_descriptions stable true\n"),
    runpy=Mock(run_path=lambda path: {"Client": lambda *_: rpc}),
    record_owner=Mock(), prefers_private_observer=lambda command: True, shutil=Mock(which=lambda _: None))
skill = ["-c", "features.omit_skill_descriptions=false"]
context = ["-c", "features.async_compaction=false"]
for args, terminal, settings in (
    (["exec", "--json", "Use /guide"], [], []),
    (["e", "--json", "Use /guide"], [], []),
    (["--approve-for-me", "Use /guide"], skill, []),
    (["--approve-for-me", *context, "Use /guide"], skill, context),
    (["resume", session, "--cd", workspace, *context, "Use /guide"], skill, context),
):
    try:
        launch(Path(state), "test", "generation", workspace, ["codex", *args])
    except SystemExit as result:
        assert result.code == 0
    else:
        raise AssertionError("connected launch did not return the client status")
    assert servers[-1][:-2] == ["codex", "app-server", *skill,
                              "-c", 'project_doc_fallback_filenames=["CLAUDE.md"]', *settings], servers[-1]
    assert clients[-1] == ["codex", "--remote", servers[-1][-1], *terminal, *args], clients[-1]
assert len(servers) == len(clients) == 5
PYROUTES
printf 'ok - the terminal preserves skill and context settings while exec leaves native overrides to the server\n'

# A replacement can gain a second, distinct instruction document. Preserve
# its native precedence, the exact saved chat and the original task text.
printf 'Apply project conventions.\n' > "$workspace/AGENTS.md"
exercise_catalog() {
  local response=$1
  shift
  PATH="$fakebin:$PATH" CODEX_HOME="$codex_home" FM_TEST_CODEX_ARGS="$TMP_ROOT/args" \
    FM_TEST_PROBE_LOG="$TMP_ROOT/probes" FM_TEST_CODEX_DESCRIPTIONS="$response" \
    FM_TEST_CODEX_SERVER_ARGS="$TMP_ROOT/server-args" FM_TEST_CODEX_RESULT="$workspace/result" \
    python3 "$ROOT/bin/fm-codex-activity.py" launch "$state" "$task" "$gen" "$workspace" \
      "$fakebin/codex" "$@" > "$TMP_ROOT/fallback.log" 2>&1
}
rm -f "$TMP_ROOT/server-args"
exercise_catalog omit resume "$session" --cd "$workspace" --approve-for-me 'Keep /operator-invoked'
printf '%s\n' -c 'features.omit_skill_descriptions=false' resume "$session" --cd "$workspace" \
  --approve-for-me 'Keep /operator-invoked' > "$TMP_ROOT/expected-resume"
cmp "$TMP_ROOT/expected-resume" "$TMP_ROOT/args"
[ ! -e "$TMP_ROOT/server-args" ]
for choice in --approve-for-me --dangerously-bypass-approvals-and-sandbox '--sandbox=workspace-write'; do
  exercise_catalog omit resume "$session" --cd "$workspace" "$choice" 'Keep /operator-invoked'
  printf '%s\n' -c 'features.omit_skill_descriptions=false' resume "$session" --cd "$workspace" \
    "$choice" 'Keep /operator-invoked' > "$TMP_ROOT/expected-resume"
  cmp "$TMP_ROOT/expected-resume" "$TMP_ROOT/args"
  [ ! -e "$TMP_ROOT/server-args" ]
done
exercise_catalog omit -c 'developer_instructions="Review the target guide"' exec --json 'Use /guide'
[ ! -e "$TMP_ROOT/server-args" ]
grep -Fxq 'developer_instructions="Review the target guide"' "$TMP_ROOT/args"
printf 'ok - permission overrides and configured exec calls stay on the local client\n'
for response in unavailable malformed; do
  exercise_catalog "$response" --approve-for-me 'original task'
  printf '%s\n' --approve-for-me 'original task' > "$TMP_ROOT/expected-unchanged"
  cmp "$TMP_ROOT/expected-unchanged" "$TMP_ROOT/args"
  if grep -q 'omit_skill_descriptions' "$TMP_ROOT/server-args"; then exit 1; fi
done
cp "$TMP_ROOT/probes" "$TMP_ROOT/before-remote"
rm "$workspace/AGENTS.md"
exercise_catalog omit --remote unix:///fixture --approve-for-me 'original task'
printf 'Apply project conventions.\n' > "$workspace/AGENTS.md"
printf '%s\n' --remote unix:///fixture --approve-for-me 'original task' > "$TMP_ROOT/expected-remote"
cmp "$TMP_ROOT/expected-remote" "$TMP_ROOT/args"
cmp "$TMP_ROOT/before-remote" "$TMP_ROOT/probes"
printf 'ok - descriptions follow exact resumes and unavailable or remote capabilities keep their original command\n'

# A newer capable server has no qualified activity binding, but its primary
# completion must still reach the configured callback. Keep real parent/file
# ownership while the portable lsof fixture projects that open descriptor.
PATH="$fakebin:$PATH" CODEX_HOME="$codex_home" python3 - \
  "$ROOT/bin/fm-codex-activity.py" "$state" "$task" "$gen" "$workspace" "$rollout" "$TMP_ROOT" <<'PYNOTIFY'
import json
from pathlib import Path
import subprocess
import sys
activity, state, task, gen, workspace, rollout, scratch = sys.argv[1:]
state, rollout, scratch = Path(state), Path(rollout), Path(scratch)
workspace = str(Path(workspace).resolve())
session = json.loads(rollout.read_text().splitlines()[0])["payload"]["id"]
(state / (task + ".busy-gen")).write_text(gen + "\n")
rows = [{"type": "session_meta", "payload": {"id": session, "cli_version": "0.167.0", "source": "vscode", "cwd": workspace}},
        {"type": "event_msg", "payload": {"type": "task_started", "turn_id": "primary-turn"}},
        {"type": "event_msg", "payload": {"type": "task_complete", "turn_id": "primary-turn"}}]
rollout.write_text("".join(json.dumps(row) + "\n" for row in rows))
delivered = scratch / "notification.json"
program = [sys.executable, "-c", "import pathlib,sys; pathlib.Path(sys.argv[1]).write_text(sys.argv[2])", str(delivered)]
sessions = Path(dict(line.split('=', 1) for line in (state / (task + '.meta')).read_text().splitlines())['sessions_file'])
records = [json.loads(line) for line in sessions.read_text().splitlines()]
records[-1]['session'] = None
records[-1]['reason'] = 'awaiting-transcript'
sessions.write_text(''.join(json.dumps(row) + '\n' for row in records))
def notify(thread):
    subprocess.run([sys.executable, activity, "notify", str(state), task, gen, workspace,
                    json.dumps(program), json.dumps({"thread-id": thread})], check=True)
with rollout.open("rb"):
    notify(session)
    assert delivered.is_file(), "primary completion was dropped"
    assert json.loads(delivered.read_text())["thread-id"] == session, "wrong thread completion was forwarded"
    assert json.loads(sessions.read_text().splitlines()[-1])['session'] == str(rollout), "completion did not bind its verified session"
    verdict = subprocess.check_output([sys.executable, activity, "classify", str(state), task], text=True).strip()
    assert verdict == "unknown codex-unverified", verdict
    delivered.unlink()
    notify("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
    assert not delivered.exists(), "guardian completion was forwarded"
    (state / (task + ".busy-gen")).write_text("replacement\n")
    notify(session)
    assert not delivered.exists(), "old generation completion was forwarded"
PYNOTIFY
printf 'ok - newer native primary notification forwards; guardian and stale callbacks do not; activity stays unqualified\n'

# Exercise the actual launcher and callback without relying on lsof or /proc. The captured
# title callback has a different, ephemeral thread; a persisted guardian is also
# auxiliary. Neither may touch the watcher marker or change its ledger record.
cat > "$fakebin/codex" <<'PYCLI'
#!/usr/bin/env python3
import json, os, subprocess, sys
if sys.argv[1:] == ["--version"]:
    print("codex-cli 0.169.0")
    raise SystemExit(0)
args = iter(sys.argv[1:])
for arg in args:
    if arg in ("-c", "--config"):
        value = next(args)
        if value.startswith("notify="):
            callback = json.loads(value.partition("=")[2])
for event in json.loads(os.environ["FM_TEST_CALLBACKS"]):
    subprocess.run([*callback, json.dumps(event)], check=True)
PYCLI
chmod +x "$fakebin/codex"
PATH="$fakebin:$PATH" CODEX_HOME="$codex_home" python3 - \
  "$ROOT/bin/fm-codex-activity.py" "$ROOT/bin/fm-busy-event.sh" "$state" "$workspace" "$rollout" "$fakebin/codex" <<'PYCLI'
import json, os
from pathlib import Path
import shlex, subprocess, sys
activity, writer, state, workspace, rollout, codex = sys.argv[1:]
state, rollout = Path(state), Path(rollout)
task = "notify-proof"
gen = subprocess.check_output(["bash", writer, "arm", str(state), task], text=True).strip()
marker = state / (task + ".turn-ended")
record = state / (task + ".busy-state")
program = ["bash", "-c", shlex.join(["bash", writer, "apply", str(state), task, "idle", "--gen", gen,
                                   "--source", "codex-notify", "--event", "turn-complete", "--turn-ended"])]
primary = json.loads(rollout.read_text().splitlines()[0])["payload"]["id"]
# This persisted fixture deliberately uses a newer version, as notify ownership
# is independent of the separate Linux activity classifier's version pin.
header = {"type": "session_meta", "payload": {"id": primary, "cli_version": "0.169.0",
          "source": "cli", "cwd": workspace}}
rollout.write_text(json.dumps(header) + "\n")
title = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
guardian = "bbbbbbbb-bbbb-cccc-dddd-eeeeeeeeeeee"
guardian_path = rollout.with_name("rollout-test-" + guardian + ".jsonl")
guardian_path.write_text(json.dumps({"type": "session_meta", "payload": {
    "id": guardian, "source": {"subagent": {"other": "guardian"}}, "cwd": workspace}}) + "\n")
def emit(thread):
    env = dict(os.environ, FM_TEST_CALLBACKS=json.dumps([{"type": "agent-turn-complete", "thread-id": thread}]))
    subprocess.run([sys.executable, activity, "launch", str(state), task, gen, workspace, codex,
                    "--config=notify=" + json.dumps(program), "real work"], env=env, check=True)
for auxiliary in (title, guardian):
    emit(auxiliary)
    assert not marker.exists(), "auxiliary callback woke the watcher"
    assert "state=busy" in record.read_text(), "auxiliary callback settled the worker"
emit(primary)
assert marker.exists(), "real worker completion did not wake the watcher"
assert "state=idle" in record.read_text(), "real worker completion did not settle the ledger"
marker.unlink()
subprocess.run(["bash", writer, "arm", str(state), task], check=True, stdout=subprocess.DEVNULL)
emit(primary)
assert not marker.exists(), "old incarnation woke its replacement"
PYCLI
printf 'ok - CLI launch ignores ephemeral title and guardian callbacks; real completion wakes; stale generation stays silent\n'

# The existing session CLI is also the lifecycle read surface for consumers.
FM_SESSION_TOOL="${FM_TEST_SESSIONS_TOOL:-$ROOT/bin/fm_task_sessions.py}" \
FM_SESSION_ROOT="$ROOT" FM_SESSION_LAB="$TMP_ROOT/lifecycle" FM_DIAGNOSTICS_HOME="$TMP_ROOT/diagnostics" python3 - <<'PYLIFECYCLE'
import json, os, pathlib, subprocess, sys
lab=pathlib.Path(os.environ['FM_SESSION_LAB']); state=lab/'state'; state.mkdir(parents=True)
tool=os.environ['FM_SESSION_TOOL']; sessions=lab/'data/task/sessions.jsonl'
def command(*args, payload=None):
    return subprocess.check_output([sys.executable,tool,*args],input=payload,text=True)
def launch(gen, project='/project/shared', task='task'):
    target=lab/'data'/task/'sessions.jsonl'
    (state/(task+'.meta')).write_text(f'harness=codex\nmodel=test-model\neffort=high\nspawned_at=same-second\nbusy_gen={gen}\nspawn_gen={gen}\nproject={project}\nsessions_file={target}\n')
    command('start',str(state),task)
def bind(gen, path, task='task'):
    command('bind',str(state),task,gen,payload=json.dumps({'transcript_path':path}))
def rows(task='task', *filters):
    return [json.loads(x) for x in command('list',str(lab),'--task',task,*filters).splitlines()]
launch('one'); bind('one','/transcript/one')
a=rows()[0]
assert (a['project'],a['status'],a['reason'])==('/project/shared','active',None), a
launch('two'); bind('one','/transcript/stale')
pending=rows()[-1]
assert pending['session'] is None and pending['reason']=='awaiting-transcript'
bind('two',None)
assert rows()[-1]['reason']=='missing-transcript-path'
subprocess.run([sys.executable,str(pathlib.Path(os.environ['FM_SESSION_ROOT'])/'bin/fm-codex-activity.py'),
                'bind-session',str(state),'task','two',str(lab),'999999999'],check=True)
assert rows()[-1]['reason']=='engine-exited-before-bind'
bind('two','/transcript/two'); bind('two','/transcript/two')
a,b=rows(); assert a['status']=='archived' and b['status']=='active'
assert (a['session'],b['session'])==('/transcript/one','/transcript/two')
# Same project permits independent active tasks; host has an explicit null project.
launch('other',task='other'); launch('host',project='',task='host')
assert rows('host')[0]['project'] is None
active=[json.loads(x) for x in command('list',str(lab),'--project','/project/shared','--status','active').splitlines()]
assert {x['task'] for x in active}=={'task','other'}, active
# Historical rows are read honestly and never rewritten merely by querying.
sessions.write_text(sessions.read_text()+json.dumps(dict(harness='claude',model=None,effort=None,started_at=None,session=None))+'\n')
before=sessions.read_bytes(); legacy=rows()[-1]
assert legacy['project'] is None and legacy['status']=='unknown' and legacy['reason']=='legacy-unrecorded'
assert sessions.read_bytes()==before
# Resuming an archived transcript in a new generation preserves both launches.
launch('three'); bind('three','/transcript/one')
assert len(rows())==4 and rows()[-1]['status']=='active'
assert len(rows('task','--status','archived'))==2
# Diagnostic fields are anonymized by the existing writer, without path disclosure.
events=[json.loads(x) for x in (pathlib.Path(os.environ['FM_DIAGNOSTICS_HOME'])/'firstmate/events.jsonl').read_text().splitlines()]
links=[x for x in events if x['e']=='session.link']
assert {'stale-generation','missing-transcript-path','engine-exited-before-bind','transcript-linked'} <= {x['reason'] for x in links}, links
assert all(x['task'].startswith('live-') and '/' not in json.dumps(x) for x in links)
print('ok - sessions retain launch identity, project, active/archive state and binding diagnostics')
PYLIFECYCLE
