#!/usr/bin/env bash
# Client backfill through the public CLI: dry review, corroboration, selective
# apply, unique sessions versus model buckets, cache re-read and exact restore.
set -euo pipefail
# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot usage-recovery)
export FM_LIVE=0
test_usage_batch() (
  local home="$TMP_ROOT/usage-home" probe="$TMP_ROOT/bin"
  mkdir -p "$home/state" "$home/data" "$home/config" "$probe"
  export FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" FM_STATE_OVERRIDE="$home/state"
  export FM_CONFIG_OVERRIDE="$home/config" FM_DIAGNOSTICS_HOME="$home/stats" FM_DIAGNOSTICS=1
  export FM_USAGE_PYTHON
  FM_USAGE_PYTHON=$(command -v python3)
  cat > "$probe/python3" <<'SH'
#!/usr/bin/env bash
case "$*" in *fm_task_usage.py*) printf 'usage\n' >> "$FM_HOME/calls" ;; esac
exec "$FM_USAGE_PYTHON" "$@"
SH
  chmod +x "$probe/python3"
  export PATH="$probe:$PATH"
  python3 -IB - "$ROOT/bin" "$home" <<'PY'
from pathlib import Path
import json,sys
from unittest.mock import patch
sys.path.insert(0,sys.argv[1])
import fm_task_usage as usage
home=Path(sys.argv[2])
session=home/'sessions/day/rollout-one.jsonl'
session.parent.mkdir(parents=True)
session.write_text(json.dumps(dict(type="session_meta",payload=dict(id="verified",session_id="one")))+"\n")
for i in range(12):
    name=f"task-{i:02d}"
    folder=home/'data'/name
    folder.mkdir()
    (home/'state'/(name+'.meta')).touch()
    row=dict(harness='codex',model=None,effort=None,session=str(session),started_at='2026-11-01T00:01:00Z')
    (folder/'sessions.jsonl').write_text(json.dumps(row)+"\n")
calls=[]
load=usage.RolloutIndex.load
def observe(index,root):
    calls.append(root)
    return load(index,root)
with patch.object(usage.RolloutIndex, 'load', observe):
    assert usage.refresh_active(home/'state', home/'data') == 0
assert calls == [session.parents[1]], calls
PY
  # One malformed task cannot prevent an unrelated task from refreshing.
  printf '123\n' > "$home/data/task-01/sessions.jsonl"
  rm -f "$home/data/task-11/usage.json"
  bash "$ROOT/bin/fm-watch.sh" --refresh-usage
  [ "$(wc -l < "$home/calls")" -eq 1 ] || fail 'usage started a new interpreter per task'
  assert_present "$home/data/task-11/usage.json" 'one failed task prevented the last refresh'
  jq -es 'any(.[]; .operation=="watcher-stage" and .stage=="usage" and .rc==1 and .ms>=0)' \
    "$home/stats/firstmate/events.jsonl" >/dev/null || fail 'usage duration or partial failure was not recorded'
  pass 'one interpreter and one index per session root refresh the whole roster and isolate task errors'
)
test_usage_batch
if [ "${FM_TEST_ONLY:-}" = usage-batch ]; then exit 0; fi
python3 -B - "$ROOT" "$TMP_ROOT" <<'PY'
import copy, json, os, pathlib, subprocess, sys
root, base = map(pathlib.Path, sys.argv[1:])
home = base/'client'; claude = base/'claude/project'; codex = base/'sessions/day'
for path in (home/'state', home/'data', claude, codex): path.mkdir(parents=True)
cmd = [sys.executable, '-B', str(root/'bin/fm_task_sessions.py'), 'backfill', str(home), str(claude.parent), str(codex.parent)]
def cli(*args, ok=True):
    env = dict(os.environ, PYTHONDONTWRITEBYTECODE='1')
    env.pop('FM_FLEET_LEDGER', None)
    p = subprocess.run(cmd+list(args), env=env, capture_output=True, text=True)
    assert (p.returncode == 0) == ok, (p.returncode, p.stdout, p.stderr)
    return json.loads(p.stdout) if ok else p.stderr

def lines(path, rows): path.write_text(''.join(json.dumps(r)+'\n' for r in rows))
def contract(task, owner=home):
    return f'Your steering inbox is `{owner}/state/{task}.inbox`; this exact path belongs to your current task'
def transcript(name, minute, link=None, model='gpt-6.1-sol'):
    path = codex/('rollout-'+name+'.jsonl')
    rows = [dict(type='session_meta', timestamp=f'2026-11-01T00:{minute:02d}:00Z', payload=dict(session_id=name, cwd='/tmp/unrelated')),
        dict(type='turn_context', payload=dict(model=model, effort='high')),
        dict(type='token_usage_record', payload=dict(usage=dict(input_tokens=100,cached_input_tokens=80,output_tokens=10)))]
    if link: rows.append(dict(type='response_item', payload=dict(text=link)))
    lines(path, rows)
    return path
for task, minute in [('explicit',0), ('inferred',15), ('ambiguous',30), ('missing',50), ('rejected',40)]:
    folder=home/'data'/task; folder.mkdir()
    lines(folder/'sessions.jsonl', [dict(harness='codex', model=None, effort=None, started_at=f'2026-11-01T00:{minute:02d}:00Z', session=None)])
    (folder/'usage.json').write_text('{"legacy": "retain exact bytes"}\n')
# Exercise P02 lifecycle preservation and P08 pinned prices during apply.
folder=home/'data/explicit'
row=json.loads((folder/'sessions.jsonl').read_text())
row.update(project='/local/project',status='archived',launch='historical-launch',reason='awaiting-transcript')
lines(folder/'sessions.jsonl',[row])
pricing=json.loads((root/'bin/fm_task_prices.json').read_text())
pricing.update(version='fixture-pinned',verified='2000-01-01')
(folder/'usage.json').write_text(json.dumps(dict(by=[],unknown=['no-session'],estimated=False,pricing=pricing)))
explicit=transcript('explicit',0,contract('explicit'))
# A single transcript with two models is one unique session and two buckets.
with explicit.open('a') as f:
    for row in [dict(type='turn_context', payload=dict(model='gpt-6.1-terra',effort='low')),
                dict(type='token_usage_record', payload=dict(usage=dict(input_tokens=200,cached_input_tokens=0,output_tokens=10)))]:
        f.write(json.dumps(row)+'\n')
inferred=transcript('inferred',15)
inferred.write_text(inferred.read_text().replace('00:15:00Z','00:15:05Z'))
transcript('ambiguous-a',30); transcript('ambiguous-b',31)
transcript('rejected',40); transcript('foreign',50,contract('missing',base/'other-home'))
# Claude uses its existing assistant/API request format and task cwd evidence.
lines(claude/'main.jsonl', [dict(type='user',timestamp='2026-11-01T02:00:00Z',cwd='/tmp/claude-task'),
    dict(type='api-request',params=dict(model='sonnet',output_config=dict(effort='medium'))),
    dict(type='assistant',message=dict(id='one',model='claude-sonnet-5-5',usage=dict(input_tokens=100,output_tokens=10)))])
(home/'data/claude-task').mkdir()
lines(home/'data/claude-task/sessions.jsonl', [dict(harness='claude',model='sonnet',effort='medium',started_at='2026-11-01T02:00:00Z',session=None)])
(home/'data/no-anchor').mkdir()
def snapshot(): return {str(p.relative_to(home)):p.read_bytes() for p in home.rglob('*') if p.is_file()}
before=snapshot(); review=cli(); assert snapshot()==before, 'dry run wrote files'
# A prior session index belongs to ordinary refresh. Neither a review nor
# an accepted backfill can replace it with an index of the supplied roots.
index = home/'data/.codex-rollout-index.json'
index.write_bytes(b'{"previous":{}}\n')
before=snapshot()
cli()
assert snapshot()==before, 'review replaced the normal rollout index'
by={t['task_id']: t for t in review['tasks']}
assert {k:v['confidence'] for k,v in by.items()} == dict(explicit='explicit',inferred='inferred',ambiguous='ambiguous',missing='unknown',rejected='inferred',**{'claude-task':'explicit','no-anchor':'unknown'})
assert by['missing']['missing_reason']=='no-nearby-transcript'
assert by['no-anchor']['missing_reason']=='no-recorded-anchor-or-explicit-link'
assert by['claude-task']['candidates'][0]['session']['model']=='claude-sonnet-5-5'
session_cli=[sys.executable, '-B', str(root/'bin/fm_task_sessions.py')]
launch=home/'data/launch'; launch.mkdir()
(home/'state/launch.meta').write_text('\n'.join([
    'harness=claude', 'model=sonnet', 'effort=medium', 'spawned_at=2026-11-01T02:00:00Z',
    'busy_gen=gen', 'sessions_file='+str(launch/'sessions.jsonl')])+'\n')
subprocess.run(session_cli+['start',str(home/'state'),'launch'], check=True)
subprocess.run(session_cli+['bind',str(home/'state'),'launch','gen'],
               input=json.dumps(dict(transcript_path=str(claude/'main.jsonl'))), text=True, check=True)
record=json.loads((launch/'sessions.jsonl').read_text())
assert (record['model'],record['observed_model'],record['observed_effort']) == ('sonnet','claude-sonnet-5-5','medium')
saved=(launch/'sessions.jsonl').read_bytes()
subprocess.run(session_cli+['bind',str(home/'state'),'launch','gen'],
               input=json.dumps(dict(transcript_path=str(claude/'main.jsonl'))), text=True, check=True)
assert (launch/'sessions.jsonl').read_bytes()==saved
legacy=home/'data/legacy'; legacy.mkdir()
lines(legacy/'sessions.jsonl',[dict(harness='claude',model='sonnet',effort='high',session=None)])
listed=json.loads(subprocess.check_output(session_cli+['list',str(home),'--task','legacy'],text=True))
assert listed['model']=='sonnet' and listed['observed_model'] is None and listed['observed_effort'] is None
(home/'state/launch.meta').unlink()
(launch/'sessions.jsonl').unlink(); launch.rmdir()
(legacy/'sessions.jsonl').unlink(); legacy.rmdir()
assert by['inferred']['candidates'][0]['evidence']==['session-start']
review_path=base/'review.json'; backup=base/'before.json'
by['inferred']['candidates'][0]['decision']='accept'
review_path.write_text(json.dumps(review))
assert 'corroboration required' in cli('--apply',str(review_path),'--backup',str(backup),ok=False)
assert snapshot()==before and not backup.exists(), 'failed review changed files'
by['inferred']['candidates'][0]['corroboration']='Local dispatch note names this worktree and brief.'
by['explicit']['candidates'][0]['decision']='accept'
by['claude-task']['candidates'][0]['decision']='accept'
by['rejected']['candidates'][0]['decision']='reject'
review_path.write_text(json.dumps(review))
applied=cli('--apply',str(review_path),'--backup',str(backup))
assert index.read_bytes()==before['data/.codex-rollout-index.json'], 'apply changed an unreviewed cache'
assert set(applied['applied'])=={'explicit','inferred','claude-task'}
for task in ('rejected','ambiguous','missing'):
    for file in ('sessions.jsonl','usage.json'):
        assert (home/'data'/task/file).read_bytes()==before[f'data/{task}/{file}']
usage=applied['usage']['explicit']
assert usage['unique_sessions']==1 and sum(r['sessions'] for r in usage['by'])==2
assert not usage['unknown'] and len(usage['by'])==2
assert usage['pricing']['version']=='fixture-pinned' and usage['pricing_stale']
row=json.loads((home/'data/explicit/sessions.jsonl').read_text())
assert row['project']=='/local/project' and row['status']=='archived' and row['launch']=='historical-launch' and row['reason'] is None
assert abs(sum(r['usd'] for r in usage['by'])-.000398)<1e-12
assert all(r['effort'] for r in usage['by'])
assert json.loads((home/'data/inferred/sessions.jsonl').read_text())['recovery']['confidence']=='inferred'
assert json.loads((home/'data/inferred/sessions.jsonl').read_text())['started_at']=='2026-11-01T00:15:00Z'
claude_record=json.loads((home/'data/claude-task/sessions.jsonl').read_text())
assert claude_record['model']=='claude-sonnet-5-5' and claude_record['requested_model']=='sonnet'
assert not applied['usage']['inferred']['unknown'], 'accepted nearby launch left an unbound placeholder'
after=snapshot(); assert cli('--apply',str(review_path),'--backup',str(backup))['applied']==[]
assert snapshot()==after, 'repeat changed rows'
# Unknown model retains tokens, never converts missing cost into a priced zero.
unknown=transcript('unpriced',55,contract('unpriced'),model='unknown-model')
(home/'data/unpriced').mkdir()
r=cli('--tasks','unpriced'); r['tasks'][0]['candidates'][0]['decision']='accept'
review_path.write_text(json.dumps(r))
u=cli('--apply',str(review_path),'--backup',str(base/'unpriced-before.json'))['usage']['unpriced']['by'][0]
assert u['tokens']==110 and not u['usd_known']
cli('--restore',str(base/'unpriced-before.json'))
cli('--restore',str(backup)); assert snapshot()==before, 'restore lost bytes or original absence'
assert cli('--tasks','missing')['tasks'][0]['confidence']=='unknown'
print('ok - synthetic client dry/review/apply/re-read/restore; explicit, inferred, ambiguous, rejected, unknown; unique sessions')

# Repeated response IDs across rollouts refer to one request. A model change
# or a non-null account balance never creates another session observation.
metered = home/'data/metered'; metered.mkdir()
first = transcript('metered', 10)
second = transcript('unobserved', 20, model='unpriced-model')
request = dict(type='token_usage_record', payload=dict(response_id='res-1',
    usage=dict(input_tokens=30, cached_input_tokens=25, output_tokens=5)))
def rollout(sid, model):
    return [dict(type='session_meta', payload=dict(id=sid,session_id=sid)),
            dict(type='turn_context', payload=dict(model=model))]
lines(first, rollout('metered','gpt-6.1-sol')+[request, request])
lines(codex/'rollout-metered-copy.jsonl', rollout('metered','gpt-6.1-sol')+[request])
lines(second, rollout('unobserved','unpriced-model')+[dict(request, payload=dict(request['payload'],response_id='res-2')),
    dict(type='event_msg',payload=dict(type='token_count',rate_limits=dict(credits=dict(balance=999))))])
bound = dict(harness='codex',session=str(first),status='archived',launch='prior',
             closing_credits=dict(thread_id='metered',micros=1350000,observed_at='2026-12-01T00:00:00Z'))
unobserved = dict(harness='codex',session=str(second),status='active',launch='latest')
lines(metered/'sessions.jsonl', [bound, unobserved, dict(harness='codex',session=None)])
def read_meter():
    subprocess.run([sys.executable,'-B',str(root/'bin/fm_task_usage.py'),'refresh',str(metered)],check=True)
    return json.loads((metered/'usage.json').read_text())
doc = read_meter()
assert sum(r['tokens'] for r in doc['by']) == 70 and doc['priced_tokens']==35
assert doc['unpriced_models']==['unpriced-model'] and not doc['usd_complete']
assert doc['credits']==dict(basis='codex-thread-estimate',observed=1.35,observed_sessions=1,total_sessions=2,
                            unbound_launches=1,unknown_tasks=0,complete=False)
unobserved['closing_credits'] = dict(bound['closing_credits'])
lines(metered/'sessions.jsonl', [bound, unobserved])
assert read_meter()['credits']['observed']==1.35, 'a reading for a different thread was counted'
unobserved['closing_credits'].update(thread_id='unobserved', micros=600000)
lines(metered/'sessions.jsonl', [bound, unobserved])
doc=read_meter()
assert doc['credits']['complete'] and doc['credits']['observed']==1.95
assert doc['tokens_complete'] and not doc['usd_complete']
second.unlink()
doc=read_meter()
assert doc['credits']['observed']==1.95 and not doc['tokens_complete']
print('ok - partial and retired sessions, duplicate responses, credit coverage and missing prices')
PY

# A real private Unix socket and an offline protocol peer exercise the meter.
mkdir -p "$TMP_ROOT/close/state"
printf 'worktree=%s\n' "$TMP_ROOT/close" > "$TMP_ROOT/close/state/demo.meta"
FM_HOME="$TMP_ROOT/close" FM_STATE_OVERRIDE="$TMP_ROOT/close/state" FM_DATA_OVERRIDE="$TMP_ROOT/close/data" \
  python3 -B "$ROOT/tests/fixtures/codex-usage.py" demo probe
