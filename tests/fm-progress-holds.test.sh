#!/usr/bin/env bash
# Actionable progress notices respect the existing work owner's holds while
# active workers still report and standing declared waits stay quiet.
set -euo pipefail
# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
command -v tasks-axi >/dev/null || { printf 'SKIP: tasks-axi required\n'; exit 0; }
export FM_LIVE=0
python3 - "$ROOT" <<'PY'
import json, os, pathlib, subprocess, sys, tempfile, time
root = pathlib.Path(sys.argv[1])
with tempfile.TemporaryDirectory(prefix='fm-progress-holds-') as tmp:
    home = pathlib.Path(tmp)
    for name in ('data', 'state', 'config'):
        (home / name).mkdir()
    names = ['active', 'background', 'parked', 'inherited', 'layered', 'resumed', 'captain']
    (home / 'data/projects.md').write_text('- alpha [local-only] - Fixture\n- held [local-only] - Held group\n')
    (home / 'data/backlog.md').write_text('## Queued\n' + ''.join(
        '- [ ] ' + name + ' - Fixture ' + name + ' (repo: ' + ('held' if name == 'inherited' else 'alpha') + ')\n'
        for name in names))
    env = {k:v for k,v in os.environ.items() if not k.startswith(('FM_', 'TASKS_AXI_'))}
    env.update(FM_HOME=str(home), FM_SIGNAL_GRACE='0', FM_LIVE='0')
    wrapper = ['bash', str(root / 'bin/fm-tasks-axi.sh')]
    checks = 0
    def check(value, message):
        global checks
        assert value, message
        checks += 1
    def execute(argv, body=None):
        # File capture avoids waiting on pipe descriptors inherited by an
        # optional short-lived helper after the public command has returned.
        with tempfile.TemporaryFile(mode='w+') as out, tempfile.TemporaryFile(mode='w+') as err:
            p = subprocess.run(argv, env=env, input=json.dumps(body) if body else None,
                text=True, stdout=out, stderr=err, timeout=int(os.environ.get("FM_PROGRESS_TEST_TIMEOUT", "25")))
            out.seek(0); err.seek(0)
            text = out.read()
            check(p.returncode == 0, (argv, text, err.read()))
            return text
    def cli(*args, body=None):
        text = execute(wrapper + list(args), body)
        return json.loads(text) if text.lstrip().startswith('{') else text
    def apply(name, target):
        snap = cli('work', 'snapshot')
        payload = dict(op=name, target=target, expected_rev=snap['rev'], actor='captain',
                       request_id='hold-progress-' + name + '-' + target.replace(':', '-'))
        if name == 'set_pause':
            payload['reason'] = 'Authorized fixture pause'
        result = cli('work', 'apply', body=payload)
        check(result.get('state') == 'applied', result)
    def notices():
        text = cli('progress-check')
        check(isinstance(text, str), text)
        return {line.split(':', 1)[0]:line for line in text.splitlines()}
    (home / 'state/startup.meta').write_text('kind=scout\n')
    (home / 'state/startup.status').touch()
    check('startup' not in notices(), 'startup dialog with empty status owes no worker checkpoint')
    prior = 'working: previous worker attempt\n'
    (home / 'state/relaunch.meta').write_text('kind=scout\nstatus_start_bytes=%d\n' % len(prior))
    (home / 'state/relaunch.status').write_text(prior)
    check('relaunch' not in notices(), 'relaunch dialog does not inherit the prior attempt reporting obligation')
    for name in names:
        (home / 'state' / (name + '.meta')).write_text('kind=scout\n')
        (home / 'state' / (name + '.status')).write_text(
            'paused [at=1793510000]: ordinary validation/background wait\n' if name == 'background'
            else 'working [at=1793510000]: fixture work\n')
    for name in ('parked', 'resumed'):
        cli('hold', name, '--kind', 'parked', '--reason', 'Parked by owner')
    cli('hold', 'layered', '--kind', 'external', '--reason', 'Retained external condition')
    execute(['bash', str(root / 'bin/fm-captain-hold.sh'), 'hold', 'captain', '--title', 'Fixture captain',
        '--reason', 'Deliberately held', '--action', 'fixture', '--category', 'product-design', '--challenge', 'fixture', '--question', 'Keep this paused?', '--option', 'yes=Keep', '--option', 'no=Release'])
    apply('set_pause', 'project:held')
    apply('set_pause', 'task:layered')
    seed = home / 'aliases.json'
    seed.write_text(json.dumps(dict(schema='fm-work-alias-seed.v1', home=str(home),
        entries=[dict(key='task:active', alias='T-ABC', primary=True)])))
    cli('work', 'aliases-init', '--map', str(seed), '--request-id', 'progress-holds-aliases-01')
    protected = ['data/backlog.md', 'data/work-structure.json', 'data/work-aliases.json']
    baseline = {path:(home / path).read_bytes() for path in protected}
    first = notices()
    check(set(first) == {'active'}, ('held records and declared waits suppressed; active kept', first))
    for name in ('startup', 'relaunch'):
        for suffix in ('meta', 'status'):
            (home / 'state' / (name + '.' + suffix)).unlink()
    archive = home / 'data/done-archive.md'
    archive.write_text('## Archived 2026-01-01\n\n'
                       '- [x] retained-progress - Archived work (repo: alpha) (kind: scout) '
                       '(done 2026-01-01) (hold: Old decision) (hold-kind: captain)\n')
    def observe_archive():
        return json.loads(execute(['python3', '-c', '''
import json, pathlib, sys
sys.path.insert(0, sys.argv[1])
import fm_delivery, fm_work

original = fm_delivery.canonical_read
archive_reads = 0
def observed(payload):
    global archive_reads
    archive_reads += int(bool(payload.get('archive')))
    return original(payload)

fm_delivery.canonical_read = fm_work.canonical_read = observed
lines = fm_delivery.progress_check(pathlib.Path(sys.argv[2]))
print(json.dumps(dict(archive_reads=archive_reads, ids=[line.split(':', 1)[0] for line in lines])))
''', str(root / 'bin'), str(home)]))
    check(observe_archive() == dict(archive_reads=0, ids=['active']),
          'current worker records must not require retained history')
    archived_meta = home / 'state/retained-progress.meta'
    archived_status = home / 'state/retained-progress.status'
    archived_meta.write_text('kind=scout\n')
    archived_status.write_text('working: retained worker\n')
    check(observe_archive() == dict(archive_reads=1, ids=['active']),
          'an archived worker must preserve its retained hold policy')
    archived_meta.unlink()
    archived_status.unlink()
    archive.unlink()
    pause = home / 'state/.pause-general'
    pause.write_text('1\nfixture\n')
    check(notices() == {}, 'general pause suppresses a preexisting progress obligation')
    pause.write_text('1\nfixture\nactive\n')
    check(set(notices()) == {'active'}, 'general pause preserves an exempt task obligation')
    pause.unlink()
    check(set(notices()) == {'active'}, 'lifting the general pause restores the obligation')
    check(all((home / path).read_bytes() == value for path,value in baseline.items()),
          'notice read preserves all holds, groups, aliases and backlog bytes')
    check(all(not (home / 'data' / name / 'presentation.json').exists() for name in names),
          'notice filtering never fabricates a legacy checkpoint')
    # Unrelated retained work may have a status log beyond the board's read
    # bound. Progress and supervision use the owner policy without reading it.
    (home / 'data/backlog.md').write_text((home / 'data/backlog.md').read_text()
                                         + '\n## Done\n- [x] retained - Old work\n')
    with (home / 'state/retained.status').open('wb') as status:
        status.truncate(1024 * 1024 + 1)
    (home / 'state/unplanned.meta').write_text('kind=ship\nworktree=' + str(home) + '\n')
    (home / 'state/unplanned.status').write_text('working: a plan is still owed\n')
    fakebin = home / 'bin'
    fakebin.mkdir()
    git = fakebin / 'git'
    git.write_text('#!/bin/sh\nprintf "%s\\n" "$*" >> "$FM_HOME/git-probes"\nexit 1\n')
    git.chmod(0o700)
    original_path = env['PATH']
    env['PATH'] = str(fakebin) + ':' + original_path
    active = notices()
    check(set(active) == {'active', 'unplanned'}, 'unrelated history must not block active progress')
    check(all(line.endswith('missing (initial-plan-required)') for line in active.values()),
          ('routine status should produce the checkpoint obligation', active))
    view = cli('work', 'supervision', '--tasks', 'unplanned')
    check(view['tasks'] == [dict(id='unplanned', needed=True)], 'unplanned work needs supervision')
    check(not (home / 'git-probes').exists(), 'a task with no checkpoint head needs no Git probe')
    env['PATH'] = original_path
    (home / 'state/unplanned.meta').unlink()
    (home / 'state/unplanned.status').unlink()
    (home / 'state/retained.status').unlink()
    (home / 'data/backlog.md').write_bytes(baseline['data/backlog.md'])
    # A real owner resume removes the hold. The obligation now resurfaces,
    # without sending anything to a worker or altering the remaining holds.
    apply('clear_pause', 'task:resumed')
    check(set(notices()) == {'active', 'resumed'}, 'legitimate resumed task owes its initial checkpoint')
    apply('clear_pause', 'project:held')
    check('inherited' in notices(), 'cleared inherited hold restores reporting obligation')
    draft = home / 'current-input.json'
    draft.write_text(json.dumps(dict(phase='investigation', progress=dict(steps=[dict(label='Inspect', state='active')]))))
    for name in ('active', 'background', 'resumed', 'inherited'):
        receipt = cli('presentation', name, '--presentation-file', str(draft))
        check(receipt.get('ok') and receipt['lifecycle']['evidence']['current'], 'explicit checkpoint accepted')
    check(notices() == {}, 'legitimate current checkpoints clear notices without lifting other holds')
    for name, verb in (('active', 'working'), ('background', 'paused')):
        with (home / 'state' / (name + '.status')).open('a') as stream:
            stream.write(verb + ' [at=1793511000]: next real reporting boundary\n')
    current = notices()
    check(set(current) == {'active'} and all('stale' in line for line in current.values()),
          'active missed checkpoints remain actionable; paused background stays quiet')
    receipt = home / 'state/active.parked'
    receipt.write_text('park_phase=stopping\n')
    check('active' in notices(), 'incomplete park retains the checkpoint obligation')
    receipt.write_text('park_phase=stopping\npark_phase=parked\n')
    check('active' not in notices(), 'confirmed park suppresses the stale checkpoint obligation')
    receipt.unlink()
    check('active' in notices(), 'completed resume restores the checkpoint obligation')
    background = home / 'state/background.status'
    with background.open('a') as stream:
        stream.write('resolved [key=other]: unrelated answer\n')
    after_resolution = notices()
    check('background' not in after_resolution, ('unrelated resolution preserves the declared pause', after_resolution))
    with background.open('a') as stream:
        stream.write('working: validation finished; resumed\n')
    check('background' in notices(), 'resumed background without checkpoint must report')
    check(all(not (home / 'data' / name / 'presentation.json').exists() for name in ('parked', 'captain', 'layered')),
          'held legacy declarations remain unmeasured and untouched')
    status = home / 'state/active.status'
    with status.open('a') as stream:
        stream.write('needs-decision [key=review]: captain reviews the board\n')
    check('active' not in notices(), 'open captain decision owes no progress wake')
    with status.open('a') as stream:
        stream.write('resolved [key=review]: old board answered\n'
                     'needs-decision [key=review]: new board ready\n')
    check('active' not in notices(), 'resolved then needs-decision reopens the board wait')
    handled = home / 'state/active.inbox/handled'
    handled.mkdir(parents=True)
    answer = handled / '000.msg'
    answer.write_text('old board steer acknowledged after new board publication\n')
    newer = status.stat().st_mtime + 1
    os.utime(answer, (newer, newer))
    check('active' not in notices(), 'handled steer cannot close a reopened durable decision')
    with status.open('a') as stream:
        stream.write('resolved [key=other]: unrelated answer\n')
    check('active' not in notices(), 'reopened board decision survives unrelated resolution')
    with status.open('a') as stream:
        stream.write('working: board remains under review\n')
    check('active' not in notices(), 'open decision survives later worker progress')
    with status.open('a') as stream:
        stream.write('resolved [key=review]: approved\nworking: resumed\n')
    check('active' in notices(), 'resolved decision restores missed-checkpoint wake')
    inbox = home / 'state/active.inbox'
    (inbox / 'handled').mkdir(parents=True, exist_ok=True)
    (inbox / '001.msg').write_text('from-firstmate\n\nRefresh the checkpoint\n')
    check('active' not in notices(), 'pending steer prevents another progress wake')
    (inbox / '001.msg').rename(inbox / 'handled/001.msg')
    check('active' in notices(), 'handled steer with missing progress still requires action')
    cli('presentation', 'active', '--presentation-file', str(draft))
    with status.open('a') as stream:
        stream.write('working: next boundary just after publication\n')
    old = time.time() - 60
    for path in (status, home / 'state/active.meta'):
        os.utime(path, (old, old))
    env['FM_SIGNAL_GRACE'] = '30'
    check('active' not in notices(), 'just-published checkpoint retains existing grace')
    (home / 'state/new.meta').write_text('kind=scout\n')
    (home / 'state/new.status').write_text('working: just launched\n')
    check('new' not in notices(), 'just-launched worker retains existing grace')
    env['FM_SIGNAL_GRACE'] = '0'
    check('active' in notices() and 'new' in notices(), 'expired grace preserves real reporting obligations')
    print('PASS: %d progress hold public-path assertions' % checks)
PY
