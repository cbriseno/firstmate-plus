#!/usr/bin/env bash
# Exercises «Mi orden» as the work order through the public work wrapper with
# real tasks-axi: the unplaced order equals priority, a request move saves the
# visible order, sigue follows it, a new request enters by priority, yields only
# names work giving way to a request the captain placed higher, and queued
# resumes leave in that order without overtaking higher placed ready work.
set -euo pipefail
# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
command -v tasks-axi >/dev/null || { printf 'SKIP: tasks-axi required\n'; exit 0; }
export FM_LIVE=0
python3 - "$ROOT" <<'PY'
import datetime, fcntl, json, os, pathlib, shutil, subprocess, sys, tempfile, time
root = pathlib.Path(sys.argv[1])
with tempfile.TemporaryDirectory(prefix='fm-work-order-') as tmp:
    home = pathlib.Path(tmp)
    for name in ('data','state','config','fakebin','wt'):
        (home/name).mkdir()
    (home/'data/projects.md').write_text('- alpha [local-only] - Example\n')
    (home/'data/backlog.md').write_text('## In flight\n\n## Queued\n\n## Done\n')
    env = {k:v for k,v in os.environ.items() if not k.startswith('FM_') and not k.startswith('TASKS_AXI_')}
    env.update(FM_HOME=str(home), FM_LIVE='0', FM_DIAGNOSTICS_HOME=str(home/'diagnostics'),
               PATH=str(home/'fakebin')+os.pathsep+os.environ['PATH'])
    # The endpoint fixture never reaches a real server: one live worker window.
    fake = home/'fakebin/tmux'
    fake.write_text('#!/usr/bin/env bash\ncase "$1" in list-windows) echo fm-brun ;; display-message) echo codex ;; *) exit 1 ;; esac\n')
    fake.chmod(0o755)
    # Isolate host CPU pressure; capacity resources have their own coverage.
    cores = home/'fakebin/getconf'
    cores.write_text('#!/usr/bin/env bash\nif [ "$1" = _NPROCESSORS_ONLN ]; then echo 1024; else /usr/bin/getconf "$@"; fi\n')
    cores.chmod(0o755)
    wrapper = ['bash', str(root/'bin/fm-tasks-axi.sh')]
    checks = 0
    counter = 0
    def cli(*args, payload=None, raw=False):
        p = subprocess.run(wrapper+list(args), input=json.dumps(payload) if payload is not None else None, env=env, text=True, capture_output=True)
        assert p.returncode == 0, (args, p.stdout, p.stderr)
        return p.stdout if raw else json.loads(p.stdout)
    def check(value, message):
        global checks
        assert value, message
        checks += 1
    def snapshot(): return cli('work','snapshot','--order','manual')
    def apply(name, target, **kw):
        global counter
        counter += 1
        return cli('work','apply',payload=dict(op=name,target=target,expected_rev=snapshot()['rev'],actor='captain',request_id='order-request-%08d'%counter,**kw))
    def requests(s): return [g['id'] for g in s['requests']]
    def move(target, **kw):
        return apply('move', target, **kw)
    def signal(verb, scope, rev=None):
        global counter
        counter += 1
        return cli('work',verb,payload=dict(scope=scope,rev=rev or snapshot()['rev'],request_id='order-signal-%08d'%counter))
    def add(key, request, priority):
        cli('add',key,key+' task','--repo','alpha','--priority',str(priority),raw=True)
        pf = home/'presentation.json'
        pf.write_text(json.dumps({'request':{'id':request,'label':'Request '+request,'project':'alpha'}}))
        cli('presentation',key,'--presentation-file',str(pf),raw=True)
    add('a1','A',1); add('c1','C',2); add('b1','B',3); add('brun','B',3)
    add('p','A',1); add('q','C',2); add('a2','A',4)
    cli('start','brun',raw=True)
    (home/'state/brun.meta').write_text(f'window=example:fm-brun\nworktree={home}/wt\nproject={home}/wt\nkind=ship\nbackend=tmux\nmode=local-only\n')
    s = snapshot()
    check(next(t for t in s['tasks'] if t['key']=='task:brun')['state']=='running','fixture worker is running')
    check(requests(s)==['A','C','B'] and s['sigue'][:3]==['task:a1','task:p','task:c1'],'unplaced work order equals priority order')
    check(s['sigue'][-1]=='task:a2','unplaced work keeps each task at its own priority')
    check(s['yields'] is None,'the automatic order never asks anyone to give way')
    check(cli('work','continuations')['tasks'][-1]['id']=='a2','dispatch uses the actual task priority inside an unplaced request')
    check(apply('set_priority','req:B',value=0)['state']=='applied','captain saves request priority')
    check(cli('work','continuations')['tasks'][0]['id']=='b1','the saved priority changes the next dispatch')
    check(apply('set_priority','req:B',value=None)['state']=='applied','captain restores request priority')
    check(move('request:B',before='request:A',adopt_priority=1)['code']=='invalid_value','a request move never rewrites priorities')
    check(move('request:B',before='request:A')['state']=='applied','captain places a request')
    s = snapshot()
    check(requests(s)==['B','A','C'],'the move saves the visible order with the move applied')
    check(s['sigue'][0]=='task:b1' and s['yields'] is None,'sigue follows the placed request; running work already on top gives no way')
    (home/'config/lane-capacity').write_text('1\n')
    move('request:C',before='request:B')
    s = snapshot()
    check(requests(s)==['C','B','A'] and s['sigue'][0] in ('task:c1','task:q'),'ready work of the top request is dispatched first')
    check(s['yields'] and s['yields']['pause']=='task:brun' and s['yields']['for_request']=='request:C' and s['yields']['room'] is False,
          'the lowest running request gives way to a request placed higher when there is no room')
    def review(snapshot_value, *ids):
        scoped = cli('work','continuations','--details','--tasks',*ids)
        native = cli('work','continuations')
        check({k: scoped[k] for k in native} == native, 'review preserves native dispatch selection and revision')
        detail = scoped['review']
        for field in ('sigue', 'yields', 'crew', 'rev'):
            check(detail[field] == snapshot_value[field], f'review preserves the snapshot {field}')
        cards = {t['key']: t for t in snapshot_value['tasks']}
        check([t['key'] for t in detail['cards']] == ['task:' + i for i in ids], 'review returns just the requested cards')
        for card in detail['cards']:
            old = cards[card['key']]
            for field in ('title', 'state', 'backlog_state', 'priority', 'phase', 'blocked_by'):
                check(card[field] == old[field], f'review preserves card {field} of {card["key"]}')
            check(all(value == old['pause'][field] for field, value in card['pause'].items()), 'review preserves pause facts')
        return detail
    measured = review(s, 'brun', 'c1')
    check(measured['yield_label'] == 'Request C', 'review exposes the replacement request label')
    (home/'config/lane-capacity').write_text('2\n')
    check(review(snapshot(), 'brun')['yields']['room'] is True, 'a free lane preserves the candidate without requiring a yield')
    (home/'config/lane-capacity').write_text('1\n')
    # Queued resumes leave in «Mi orden», not arrival order.
    signal('pause.request','task:p',rev=measured['rev']); signal('pause.request','task:q')
    (home/'state/other.meta').write_text('kind=ship\n')
    first = signal('resume.request','task:p'); second = signal('resume.request','task:q')
    check(first['pause_state']=='queued' and second['pause_state']=='queued','both resumes wait without room')
    queue = {p['scope']: p['queue_position'] for p in snapshot()['pause_controls'] if p['queue_position']}
    check(queue=={'task:q':1,'task:p':2},'the resume queue is shown in «Mi orden»')
    (home/'state/other.meta').unlink(); (home/'config/lane-capacity').unlink()
    results = cli('work','reconcile')['results']
    check([r['request_id'] for r in results]==[second['request_id']],'the higher resume leaves first and the lower one waits behind ready placed work')
    check(next(p for p in snapshot()['pause_controls'] if p['scope']=='task:p')['state']=='queued','the lower resume stays queued')
    check(signal('resume.dequeue','task:p')['state']=='applied','remove the unrelated queued resume before testing later controls')
    # A new request enters by priority, before the first placed request it outranks.
    add('d1','D',0)
    s = snapshot()
    check(requests(s)[0]=='D' and s['sigue'][0]=='task:d1','an urgent new request enters by its priority')
    check(s['yields'] is None,'an unplaced request never makes running work give way')
    check(review(s, 'd1')['yields'] is None, 'the new unplaced task does not cause a yield')
    check(json.loads((home/'data/work-structure.json').read_text())['order'][:3]==['request:C','request:B','request:A'],'placed requests keep the captain order')
    add('a-new','D',0)
    order = [t['id'] for t in cli('work','continuations')['tasks']]
    check(order[:2] == ['d1', 'a-new'], 'the older task wins an equal-priority tie despite its name')
    cli('add','depends','Depends on newer task','--repo','alpha','--blocked-by','a-new',raw=True)
    order = [t['id'] for t in cli('work','continuations')['tasks']]
    check(order[:2] == ['a-new', 'd1'], 'releasing a dependency wins the tie before age')
    check('depends' not in order and order.index('c1') < order.index('b1'), 'the continuation respects the dependency and placed order')
    cli('done','a-new',raw=True)
    check('depends' in [t['id'] for t in cli('work','continuations')['tasks']],
          'the closed prerequisite lifts its actual dependency')
    cli('add','primary-note','Primary handoff note','--repo','alpha','--kind','primary',raw=True)
    cli('add','real-docs','Documentation work','--repo','alpha','--kind','docs',raw=True)
    projected = cli('work','continuations')
    ready = [t['id'] for t in projected['tasks']]
    check('primary-note' in [t['id'] for t in projected['primary_tasks']], 'the primary can see its own duty independently of worker capacity')
    check('primary-note' not in ready and 'real-docs' in ready, 'primary notes do not occupy worker capacity while documentation remains ready')
    check(next(t for t in projected['tasks'] if t['id']=='real-docs')['kind'] == 'docs',
          'the dispatch projection preserves the canonical worker kind')
    next_tasks = snapshot()['sigue']
    check('task:primary-note' not in next_tasks and 'task:real-docs' in next_tasks, 'primary notes do not occupy the work order')

    def plan(verb, **kw):
        state = cli('work','plan.status','--task',kw['task']) if verb=='review' else cli('work','plan.status')
        if verb=='review':
            kw['task_revision'] = state['task_revision']
        return cli('work','plan.'+verb,payload=dict(expected_rev=state['rev'],**kw))
    def dispatch(task, order_revision=None):
        args = ['work','dispatch-check','--task',task]
        if order_revision is not None:
            args += ['--order-revision', order_revision]
        p = subprocess.run(wrapper+args, env=env, text=True, capture_output=True)
        return p.returncode, json.loads(p.stdout)

    aliases = home/'data/work-aliases.json'
    seed = home/'seed.json'
    seed.write_text(json.dumps(dict(schema='fm-work-alias-seed.v1', home=str(home), entries=[])))
    cli('work','aliases-init','--map',str(seed),'--request-id','work-order-aliases')
    backlog = home/'data/backlog.md'
    today = datetime.date.today().isoformat()
    backlog.write_text(backlog.read_text().replace('## Done',
        f'- [ ] new-alias - Existing task without alias (repo: alpha) (priority: 4) (since {today})\n\n## Done'))
    before = aliases.read_bytes()
    baseline = cli('work','continuations')
    cache = home/'state/.work-continuations'
    cache.unlink(missing_ok=True)
    with (home/'data/.work.lock').open('r') as holder:
        fcntl.flock(holder, fcntl.LOCK_SH)
        check(cli('work','continuations','--poll') == baseline,'a cold reader joins another shared reader with aliases active')
        check(cache.is_file() and cli('work','continuations','--poll') == baseline,
              'a warm reader joins another shared reader with aliases active')
        check(dispatch('c1', baseline['dispatch_revision'])[0] == 0,
              'canonical preflight joins another shared reader with aliases active')
        lane_view = cli('work','continuations','--admitted-lane','brun','d1')
        check(lane_view['tasks'] == baseline['tasks'] and lane_view['admitted_lane_candidates'] == [],
              'the lane-specific view also joins the existing shared reader')
        check(aliases.read_bytes() == before,'dispatch readers never allocate aliases')
    snapshot()
    check('task:new-alias' in json.loads(aliases.read_text())['forward'],'the alias owner still synchronizes new tasks')

    # Pause the real canonical parser after it has received captured backlog
    # bytes. A native owner can then change priority and publish before the
    # projection completes. The previous bytes cannot authorize a launch.
    node = shutil.which('node', path=env['PATH'])
    shim = home/'fakebin/node'
    shim.write_text(f'''#!{sys.executable}
import json, os, pathlib, subprocess, sys, time
node = {node!r}
if os.getenv('FM_FIXTURE_PAUSE_PARSE') != '1' or sys.argv[1:2] != ['--input-type=module']:
    os.execv(node, [node, *sys.argv[1:]])
payload = sys.stdin.buffer.read()
folder = pathlib.Path(os.environ['FM_HOME'])
ready = folder/'parse-ready'
if 'text' in json.loads(payload) and not ready.exists():
    ready.touch()
    deadline = time.monotonic() + 12
    while not (folder/'release-parse').exists():
        if time.monotonic() >= deadline:
            sys.exit(3)
        time.sleep(0.02)
sys.exit(subprocess.run([node, *sys.argv[1:]], input=payload).returncode)
''')
    shim.chmod(0o755)
    with subprocess.Popen(wrapper+['work','continuations'],
                          env=dict(env, FM_FIXTURE_PAUSE_PARSE='1', FM_CANONICAL_CACHE='0'),
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as reader:
        try:
            deadline = time.monotonic() + 10
            while not (home/'parse-ready').exists() and reader.poll() is None and time.monotonic() < deadline:
                time.sleep(0.02)
            check((home/'parse-ready').exists(),'projection reached the real parser with its captured bytes')
            cli('update','c1','--priority','0',raw=True)
            check(cli('presentation','c1','--card-title','Concurrent publication')['ok'],
                  'a real owner publishes while the reader parses')
        finally:
            (home/'release-parse').touch()
        out, err = reader.communicate(timeout=15)
        check(reader.returncode == 1 and json.loads(out).get('code') == 'busy',
              ('a mixed generation must not escape', out, err))
    shim.unlink()
    reordered = cli('work','continuations','--poll')
    check(reordered['dispatch_revision'] != baseline['dispatch_revision']
          and dispatch('d1', baseline['dispatch_revision'])[1].get('code') == 'dispatch_order_changed',
          'the next selection cannot reuse the earlier priority revision')
    events = [json.loads(line) for line in (home/'diagnostics/firstmate/events.jsonl').read_text().splitlines()]
    timings = [event for event in events if event['e'] == 'work.lock']
    check({(event['verb'], event['mode']) for event in timings} >=
          {('continuations','shared'),('dispatch-check','shared'),('presentation','exclusive')},
          'the diagnostics identify the native reader and publisher by verb and mode')
    check(all('wait_ms' in event and 'hold_ms' in event and
              not {'task','tasks','path','caller','title'}.intersection(event) for event in timings),
          'lock timings contain no task identities or fields')

    add('first-after-pause','paused-first',0)
    check(apply('dispatch_first','task:first-after-pause',reason='Resume this work first')['state']=='applied',
          'captain chooses the first dispatch')
    check(signal('pause.request','task:first-after-pause')['pause_state']=='paused','the first task is initially paused')
    selected = cli('work','continuations')
    previous = selected['tasks'][0]['id']
    check(previous != 'first-after-pause' and dispatch(previous, selected['dispatch_revision'])[0] == 0,
          'a different first task can launch while the chosen task is paused')
    check(signal('resume.request','task:first-after-pause')['state']=='applied','captain lifts the first task pause')
    current = cli('work','continuations')
    check(current['tasks'][0]['id']=='first-after-pause' and dispatch('first-after-pause', current['dispatch_revision'])[0] == 0,
          'the previously paused task now comes first and can launch')
    check(dispatch(previous, selected['dispatch_revision'])[1].get('code')=='dispatch_order_changed',
          'lifting a pause invalidates a selection made before the first task became eligible')
    cli('start','first-after-pause',raw=True)
    check(dispatch(previous, current['dispatch_revision'])[0] == 0,
          'starting the first eligible task preserves the selection for the rest of the batch')
    pending = home/'state/first-after-pause.parked'
    pending.write_text('park_phase=parked\npark_cause=codex-weekly-quota\n')
    check(cli('work','continuations','--poll')['tasks'][0] == dict(id='first-after-pause',state='in_flight',kind='task'),
          'a worker parked before declaring status retains its backlog order')
    pending.unlink()
    check(cli('work','continuations','--poll')['tasks'][0]['id'] != 'first-after-pause',
          'the ready-work cache drops a resumed statusless worker from the continuation queue')
    pending.write_text('park_phase=parked\npark_cause=backlog-blocked\n')
    check(cli('work','continuations','--poll')['tasks'][0] == dict(id='first-after-pause',state='in_flight',kind='task'),
          'a statusless worker parked on backlog blockers returns to its order once unblocked')
    pending.unlink()

    def old(task):
        add(task,task,0)
        # A legacy Markdown row with no modern creation receipt.
        backlog = home/'data/backlog.md'
        backlog.write_text(''.join(
            line.split(' (since ')[0] + ' (since 2000-01-01)\n' if line.startswith('- [ ] '+task+' - ') else line
            for line in backlog.read_text().splitlines(keepends=True)))
        (home/'data'/task/'creation.json').unlink()

    old('old-aligned')
    old('old-stale')
    old('age-unknown')
    backlog = home/'data/backlog.md'
    backlog.write_text(''.join(line.replace(' (since 2000-01-01)','') if line.startswith('- [ ] age-unknown - ') else line
                               for line in backlog.read_text().splitlines(keepends=True)))
    check(dispatch('age-unknown')[1].get('code')=='plan_alignment','an undated legacy row needs plan review')
    check(dispatch('old-aligned')[1].get('code')=='plan_alignment','legacy task needs review even before a plan is registered')
    old('old-parked')
    old('old-running')
    for task in ('old-parked', 'old-running'):
        cli('start',task,raw=True)
        (home/'state'/(task+'.status')).write_text('paused: fixture wait\n')
    (home/'state/old-parked.parked').write_text('park_phase=parked\n')
    due = cli('work','continuations','--poll')['alignment_review']
    check(due.get('old-parked',{}).get('review_due') is True and 'old-running' not in due,
          'a parked old worker, whose resume needs a verdict, is listed for plan review; a running one is not')
    cards = review(snapshot(), 'old-parked', 'old-running')['cards']
    check(cards[0]['parked'] and not cards[1]['parked'], 'review distinguishes a park receipt from In flight alone')
    (home/'state/old-parked.parked').unlink()
    for task in ('old-parked', 'old-running'):
        cli('done',task,raw=True)
    plan_file = home/'plan.md'
    plan_file.write_text('Current deliverables A and B\n')
    check(plan('set',source='Current plan',path=str(plan_file))['state']=='applied','primary registers the plan')
    check(plan('review',task='old-aligned',aligned=True,reason='Matches deliverable A')['state']=='applied','current plan review is durable')
    check(plan('review',task='old-stale',aligned=False,reason='Superseded by deliverable B')['state']=='applied','negative review is durable')
    for actor in ({'FM_TASK_ID':'isolated-worker'}, {'FM_AUTODISPATCH':'1'}, {'FM_SUPERVISION_ACTOR':'branch'}):
        body = dict(expected_rev=cli('work','plan.status')['rev'], source='Unauthorized plan', revision='v2')
        refused = subprocess.run(wrapper+['work','plan.set'],input=json.dumps(body),env=dict(env,**actor),
                                 text=True,capture_output=True)
        check(refused.returncode!=0,'the worker, automatic dispatcher and supervision branch lack plan authority')
        body = dict(op='dispatch_first',target='task:old-aligned',expected_rev=body['expected_rev'],
                    request_id='unauthorized-next-dispatch',reason='This actor lacks authority')
        refused = subprocess.run(wrapper+['work','apply'],input=json.dumps(body),env=dict(env,**actor),
                                 text=True,capture_output=True,check=True)
        check(json.loads(refused.stdout)['state']=='rejected','only the primary can register a first-dispatch override')
    check(dispatch('old-aligned')==(0, {'allowed':True}),'positive review admits old work')
    sys.path.insert(0, str(root/'bin'))
    from fm_work_projection import Projection
    projected = Projection(cli('work','bootstrap'))
    check(projected.alignment_hold('old-aligned') is None and projected.alignment_hold('age-unknown')['review_due'] is True,
          'a projection decides plan review from the captured plan without its source')
    plan_file.write_text('Current deliverables A and B\nEvidence: A verified on 8 Dec\n')
    check(dispatch('old-aligned')==(0, {'allowed':True}),'an evidence note in the living plan keeps the verdict')
    (home/'data/old-aligned/brief.md').write_text("# Task\n## Captain's intent\nA changed deliverable\n")
    check(dispatch('old-aligned')[1].get('code')=='plan_alignment','a changed task brief needs a new verdict')
    check(plan('review',task='old-aligned',aligned=True,reason='The changed deliverable still supports A')['state']=='applied',
          'the new scope can be reviewed against the same plan')
    check(dispatch('old-stale')[1]['message']=='Superseded by deliverable B','negative review reports the parking reason')
    check('old-stale' not in [t['id'] for t in cli('work','continuations')['tasks']],'negative review removes old work from dispatch')
    stale = next(t for t in snapshot()['tasks'] if t['key']=='task:old-stale')
    check(stale['pause']['own']['reason']=='Superseded by deliverable B','Mi orden shows the durable parking reason')
    cli('start','old-aligned',raw=True)
    (home/'state/old-aligned.status').write_text('paused: fixture wait\n')
    cli('hold','old-aligned','--kind','parked','--reason','Original pause for the old worker',raw=True)
    plan_file.write_text('The captain replaced the current deliverables\n')
    check(plan('set',source='Current plan',path=str(plan_file))['state']=='applied','the primary registers the replaced plan')
    check(dispatch('old-aligned')[0]!=0,'positive verdict cannot carry over to a replaced plan')
    state = signal('resume.request','task:old-aligned')
    check(state.get('code')=='plan_alignment' and state['pause_state']=='paused','resume preserves the selected pause when the plan changes')

    cli('add','needs-receipt','Verify installed receipt','--repo','alpha','--kind','host',raw=True)
    cli('hold','needs-receipt','--kind','external','--reason','Waiting for primary to verify installed receipt',raw=True)
    check(signal('pause.request','task:needs-receipt')['pause_state']=='paused','independent pause has its own record')
    def primary_wait():
        return cli('work','wait.primary',payload=dict(expected_rev=cli('work','plan.status')['rev'],task='needs-receipt',
            request_id='receipt-primary-wait-0001',action='Verify installed revision and record the receipt'))
    wait = primary_wait()
    check(wait['state']=='applied','the primary-owned external wait becomes an action')
    pending = subprocess.check_output(['bash',str(root/'bin/fm-primary-action.sh'),'pending'],env=env,text=True)
    check(wait['action'] in pending and 'Verify installed revision' in pending,'a paused task still has a durable, actionable primary obligation')
    check('primary-action:needs-receipt:'+wait['action'] in (home/'state/.wake-queue').read_text(),
          'the checked action actually reaches the primary wake queue')
    receipt = next(t for t in snapshot()['tasks'] if t['key']=='task:needs-receipt')
    check(receipt['pause']['condition']['kind']=='parked' and receipt['pause']['own']['reason']=='Pausa desde el Deck',
          'conversion preserves the original reason and the independent pause')
    check(receipt['pause']['condition']['reason']=='Waiting for primary to verify installed receipt','the original hold reason stays in the task')
    subprocess.check_call(['bash',str(root/'bin/fm-primary-action.sh'),'resolve','needs-receipt',wait['action']],env=env)
    cli('hold','needs-receipt','--kind','external','--reason','Waiting for a later receipt',raw=True)
    check(primary_wait()['code']=='action_resolved','a retry cannot park a new wait behind an already resolved action')
    receipt = next(t for t in snapshot()['tasks'] if t['key']=='task:needs-receipt')
    check(receipt['pause']['condition']['kind']=='external','an unrelated later external hold stays intact')

    cli('add','action-before-pause','Verify second receipt','--repo','alpha','--kind','host',raw=True)
    cli('hold','action-before-pause','--kind','external','--reason','Waiting for a separate primary check',raw=True)
    second = cli('work','wait.primary',payload=dict(expected_rev=cli('work','plan.status')['rev'],task='action-before-pause',
        request_id='receipt-primary-wait-0002',action='Verify the separate receipt'))
    check(second['state']=='applied','the action can be recorded before a separate pause')
    check(signal('pause.request','task:action-before-pause')['pause_state']=='paused','later pause has its own receipt')
    check(signal('resume.request','task:action-before-pause')['state']=='applied','only the independent pause resumes')
    still = next(t for t in snapshot()['tasks'] if t['key']=='task:action-before-pause')
    check(still['pause']['own']['owner']=='primary' and still['pause']['own']['reason']=='Waiting for a separate primary check',
          'lifting the later pause keeps the original primary wait')
    check('action-before-pause' not in [t['id'] for t in cli('work','continuations')['tasks']],
          'pending primary action remains a dispatch condition')
    def primary_actions_tick():
        return subprocess.run(['bash','-c',
            '. "$1/bin/fm-watch.sh"; obligation_batch_reason=""; primary_action_tick',
            'work-order',str(root)],env=dict(env,FM_OBLIGATION_SECONDS='1',FM_DIAGNOSTICS='0'),
            capture_output=True,text=True,check=True)
    primary_actions_tick()
    time.sleep(1.1)
    primary_actions_tick()
    wake_queue = (home/'state/.wake-queue').read_text()
    check(any('obligation:primary-actions' in line and second['action'] in line for line in wake_queue.splitlines()),
          'a fresh watcher process repeats the unresolved checked primary action')
    reminder = next(line.split('\t',4) for line in wake_queue.splitlines() if '\tobligation:primary-actions\t' in line)
    drain = ['bash',str(root/'bin/fm-wake-drain.sh')]
    digest = subprocess.check_output(drain+['--fingerprint-row',*reminder[1:4]],env=env,text=True).strip()
    presented = subprocess.run(drain+['--select',*reminder[1:4],'--fingerprint',digest],env=env,text=True,capture_output=True,check=True)
    check('Verify the separate receipt' in presented.stdout,'the native wake drain presents the still-open action')
    check(signal('pause.request','task:action-before-pause')['pause_state']=='paused','park independently again')
    released = cli('work','wait.release',payload=dict(expected_rev=cli('work','plan.status')['rev'],
        task='action-before-pause',action=second['action']))
    keep = next(t for t in snapshot()['tasks'] if t['key']=='task:action-before-pause')
    check(released['state']=='applied' and keep['pause']['own']['reason']=='Pausa desde el Deck' and not keep['pause']['condition'],
          'resolving the primary action keeps the separate pause')
    pending = subprocess.check_output(['bash',str(root/'bin/fm-primary-action.sh'),'pending'],env=env,text=True)
    check(second['action'] not in pending,'the native primary action retires when its condition is released')
    primary_actions_tick()
    check(not (home/'state/.obligation-primary-actions').exists(),'the watcher retires the reminder after resolution')
    batch = cli('work','continuations')
    chosen = next(t['id'] for t in batch['tasks'] if t['state'] == 'queued')
    add('late-arrival','LATE',4)
    later = cli('work','continuations')
    order = [t['id'] for t in later['tasks']]
    check(order.index(chosen) < order.index('late-arrival')
          and later['dispatch_revision'] != batch['dispatch_revision']
          and dispatch(chosen, batch['dispatch_revision'])[0] == 0,
          'a task filed behind a selection changes the revision without invalidating that selection')
    check(apply('dispatch_first','task:late-arrival',reason='Dispatch the late arrival first')['state']=='applied',
          'captain places the new task first')
    order = [t['id'] for t in cli('work','continuations')['tasks']]
    check(order.index('late-arrival') < order.index(chosen)
          and dispatch(chosen, batch['dispatch_revision'])[1].get('code') == 'dispatch_order_changed',
          ('a queued task placed ahead of a selection still invalidates it', order, chosen))
    cli('done','late-arrival',raw=True)
    check(apply('set_priority','project:alpha',value=0)['state']=='applied','captain ranks the whole project first')
    add('urgent-late','URGENT',0)
    queued = [t['id'] for t in cli('work','continuations')['tasks'] if t['state'] == 'queued']
    check(all(queued.index('urgent-late') < queued.index(t) for t in ('a1','b1','a2','new-alias')),
          ('a member priority still orders work inside a ranked project', queued))
    cli('add','blocked-card','Blocked work','--repo','alpha','--blocked-by','a1',raw=True)
    check(signal('pause.request','task:b1')['pause_state']=='paused', 'fixture writes a current direct pause')
    cards = review(snapshot(), 'blocked-card', 'b1')['cards']
    check(cards[0]['blocked_by'][0]['open'] and cards[1]['pause']['own'],
          'review shows canonical blockers and the direct pause')
    cli('add','outside-project','Independent prerequisite',raw=True)
    check(apply('add_dep','project:alpha',on='task:outside-project')['state']=='applied',
          'fixture writes an inherited blocker')
    apply('set_pause','project:alpha',reason='Current inherited pause')
    cards = review(snapshot(), 'blocked-card', 'b1')['cards']
    check(all(c['pause']['inherited']['from'] == 'project:alpha' for c in cards),
          'review inherits the project pause without replacing the direct pause')
    check(all(any(b['ref'] == 'task:outside-project' and b['open'] for b in c['blocked_by']) for c in cards),
          'review retains the inherited dependency for each affected card')
    print('PASS: %d work order assertions' % checks)
PY
