"""M05 offline two-category scheduler tests."""
from collections import Counter
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
import subprocess
import sys
import threading
import time

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bench'))
import gauntlet as g
from spare_window import decide

NOW = datetime(2026, 12, 16, tzinfo=timezone.utc)


def gate(vendor, **kwargs):
    return {'decision': 'continue' if kwargs['running'] else 'start', 'reason': 'within_window'}


def task(category='a', grader='rubric'):
    return {'id': category, 'version': 1, 'category': category, 'prompt': 'approved fixture',
            'grader': grader, 'path': str(Path(__file__).resolve().parents[1] / 'bench/tasks/mechanical-extract-table'), 'rubric': {'lines': [{'id': 'a'}], 'threshold': .5}}


def model(name, vendor='claude', **extras):
    return {'model': name, 'vendor': vendor, 'effort': 'high', **extras}


def reply(request):
    return {'status': 'ok', 'answer': '{"scores":{"a":1}}', 'usage': {'input': 5, 'output': 2}}


def test_build_order_and_stale():
    models = [model('fresh', last_run=NOW.isoformat()), model('old', last_run=(NOW-timedelta(weeks=7)).isoformat()),
              model('new', arrival=True, probe_efforts=['medium'])]
    jobs = g.build_jobs(models, ['a', 'b'])
    assert len(jobs) == 7
    assert [j['model'] for j in jobs] == ['new'] * 3 + ['old'] * 2 + ['fresh'] * 2
    assert sum(j['probe'] for j in jobs) == 1
    assert g.stale(models[1]['last_run'], NOW)
    assert not g.stale(models[0]['last_run'], NOW)
    queue = g.answer_queue(jobs, [task('a'), task('b')])
    assert len(queue) == 19
    assert len({i['answer_id'] for i in queue}) == 19


def test_concurrency_judging_and_auto(tmp_path, monkeypatch):
    active, maxima = Counter(), Counter()
    lock = threading.Lock()
    def dispatch(request):
        v = request['vendor']
        assert Path(request['temp_dir']).is_dir()
        with lock:
            active[v] += 1
            maxima[v] = max(maxima[v], active[v])
        time.sleep(.01)
        with lock:
            active[v] -= 1
        return reply(request)
    monkeypatch.setattr(g, 'grade_answer', lambda *a: {'status': 'pass'})
    jobs = g.build_jobs([model('a'), model('b', 'codex'), model('c', 'google')], ['a', 'b'])
    result = g.Runner(tmp_path, dispatch=dispatch, gate=gate).tick(g.answer_queue(jobs, [task(), task('b', 'exact')]))
    assert maxima == {'claude': 2, 'codex': 2, 'google': 2}
    answers = [r for r in result['calls'] if r['role'] == 'answer']
    judges = [r for r in result['calls'] if r['role'] == 'judge']
    assert len(answers) == 15 and len(judges) == 6
    assert all(r['model'] == g.JudgePanel(reply).judges[r['vendor']] for r in judges)
    assert all(r['task_id'] == 'a' for r in judges)
    assert len(result['outcomes']) == 15
    assert result['queued'] == 0
    assert not list(tmp_path.glob('runs/*/call-*'))


@pytest.mark.parametrize('failure', ['quota', 'timeout', 'cli_error'])
def test_attempt_ttft_failure(tmp_path, failure):
    n = 0
    def dispatch(request):
        nonlocal n
        n += 1
        if n == 1:
            return {'status': 'unknown', 'failure_category': failure}
        return {**reply(request), 'time_to_first_token_ms': 12}
    q = g.answer_queue(g.build_jobs([model('a')], ['a']), [task()])[:1]
    result = g.Runner(tmp_path, dispatch=dispatch, gate=gate).tick(q)
    rows = result['calls']
    assert [r['attempt'] for r in rows if r['role'] == 'answer'] == [1, 2]
    assert rows[0]['time_to_first_token_ms'] is None
    assert rows[1]['time_to_first_token_ms'] == 12
    assert rows[0]['failure_category'] == ('rate_limit' if failure == 'quota' else failure)


def test_windows_and_resume(tmp_path):
    left = {'claude': 20, 'codex': 20, 'google': None}
    def reader(v):
        return {'vendor': v, 'left_percent': left[v], 'observed_at_utc': NOW.isoformat(),
                'resets_at_utc': (NOW+timedelta(hours=3)).isoformat()}
    def window(v, **kwargs):
        return decide(v, reader=reader, now=NOW, running=kwargs['running'])
    def dispatch(r):
        left[r['vendor']] = 7
        return reply(r)
    q = g.answer_queue(g.build_jobs([model('a'), model('b', 'google')], ['a']), [task()])
    runner = g.Runner(tmp_path, dispatch=dispatch, gate=window)
    result = runner.tick(q)
    assert result['queued'] > 0
    assert not any(r['vendor'] == 'google' for r in result['calls'])
    assert sum(r['vendor'] == 'claude' for r in result['calls']) <= 2
    left.update(claude=20, codex=20, google=20)
    resumed = g.Runner(tmp_path, dispatch=reply, gate=window).tick()
    assert resumed['queued'] == 0


def test_stale_alert_consecutive(tmp_path):
    now = NOW
    def window(v, **kwargs):
        return {'decision': 'queued', 'reason': 'stale_reading'}
    runner = g.Runner(tmp_path, gate=window, clock=lambda: now)
    assert not runner.tick()['alerts']
    now += timedelta(hours=2)
    assert len(runner.tick()['alerts']) == 3
    runner.gate = gate
    assert not runner.tick()['alerts']
    runner.gate = window
    assert not runner.tick()['alerts']


def test_timer_and_powershell_parse():
    root = Path(g.__file__).parent
    assert 'OnCalendar=*-*-* *:17:00' in (root/'systemd/bench-gauntlet.timer').read_text()
    command = "$e=$null; $t=$null; [void][System.Management.Automation.Language.Parser]::ParseFile('" + str(root/'run-gauntlet.ps1').replace("'", "''") + "',[ref]$t,[ref]$e); if($e.Count){exit 1}"
    result = subprocess.run(['pwsh', '-NoProfile', '-Command', command], capture_output=True, text=True)
    assert result.returncode == 0, result.stderr


def one(vendor='claude', grader='rubric'):
    return g.answer_queue(g.build_jobs([model('contender', vendor)], ['a']), [task(grader=grader)])[:1]


def test_probe_three_tasks_best_category():
    m = model('new', arrival=True, probe_efforts=['low', 'medium'], category_scores={'b': .9, 'a': .2})
    jobs = g.build_jobs([m], ['a', 'b', 'c'])
    probes = [j for j in jobs if j['probe']]
    assert len(probes) == 2
    assert {j['category'] for j in probes} == {'b'}
    tasks = [{**task('b'), 'id': str(i)} for i in range(5)]
    queue = g.answer_queue(probes, tasks)
    assert len(queue) == 6
    assert Counter(i['task']['id'] for i in queue) == {'0': 2, '1': 2, '2': 2}
    del m['category_scores']
    assert {j['category'] for j in g.build_jobs([m], ['c', 'b']) if j['probe']} == {'c'}


def test_judge_failure_pauses_and_resumes(tmp_path):
    def fail(r):
        return {'status': 'unknown', 'failure_category': 'quota'} if r['purpose'] == 'judge' else reply(r)
    runner = g.Runner(tmp_path, dispatch=fail, gate=gate)
    for i in range(3):
        result = runner.tick(one() if i == 0 else None)
        assert result['queued'] == 1
        saved = json.loads((tmp_path/'queue.json').read_text())
        assert len(saved['judgments']) == 1
        assert next(iter(saved['judgments'].values()))['status'] == 'paused'
        assert all(o['status'] == 'paused' for o in result['outcomes'])
    runner.dispatch = reply
    result = runner.tick()
    assert result['queued'] == 0
    assert result['outcomes'][0]['grade']['status'] == 'ok'
    assert json.loads((tmp_path/'queue.json').read_text())['judgments'] == {}


@pytest.mark.parametrize('vendor', ['claude', 'codex'])
def test_other_vendor_and_windows(tmp_path, vendor):
    runner = g.Runner(tmp_path, dispatch=reply, gate=lambda v, **kw: {'decision': 'start' if v == vendor else 'queued', 'reason': 'within_window' if v == vendor else 'outside_window'})
    result = runner.tick(one(vendor))
    assert [c['vendor'] for c in result['calls']] == [vendor]
    assert result['queued'] == 1
    saved = json.loads((tmp_path/'queue.json').read_text())
    assert {i['vendor'] for i in saved['queue']} == set(runner.panel.judges) - {vendor}
    runner.gate = gate
    result = runner.tick()
    assert {c['vendor'] for c in result['calls']} == set(runner.panel.judges) - {vendor}


@pytest.mark.parametrize('failure,expected', [('identity','identity'), ('transport','timeout'), ('quota','rate_limit'), ('timeout','timeout'), ('other','cli_error'), (TimeoutError(),'timeout'), (subprocess.TimeoutExpired('fake',1),'timeout'), (ValueError(),'cli_error')])
def test_failure_mapping(tmp_path, failure, expected):
    def dispatch(r):
        if isinstance(failure, Exception):
            raise failure
        return {'status':'unknown', 'failure_category':failure, 'resolved_model':'rerouted'}
    result = g.Runner(tmp_path, dispatch=dispatch, gate=gate).tick(one())
    assert all(c['failure_category'] == expected for c in result['calls'])
    if expected == 'identity':
        assert all(c['resolved_model'] is None for c in result['calls'])


@pytest.mark.parametrize('broken', ['grade', 'ledger', 'malformed'])
def test_call_errors_durable_queue(tmp_path, monkeypatch, broken):
    original = g.per_call_record
    n = 0
    def record(*a):
        nonlocal n
        n += 1
        if n == 1 and broken == 'ledger':
            raise ValueError('fixture ledger')
        return original(*a)
    monkeypatch.setattr(g, 'per_call_record', record)
    def grade(*a):
        if broken == 'grade':
            raise ValueError('fixture grade')
        return {'status': 'pass'}
    monkeypatch.setattr(g, 'grade_answer', grade)
    def dispatch(r):
        assert (tmp_path/'queue.json').exists()
        assert json.loads((tmp_path/'queue.json').read_text())['queue']
        return {'status':'ok'} if broken == 'malformed' else reply(r)
    q = one(grader='exact') * 2
    result = g.Runner(tmp_path, dispatch=dispatch, gate=gate).tick(q)
    assert result['queued'] == 0
    assert len(result['calls']) + sum(o.get('status') == 'failed' for o in result['outcomes']) >= 2
    assert not json.loads((tmp_path/'queue.json').read_text())['queue']


def test_gate_once_per_wakeup(tmp_path):
    counts = Counter()
    def closed(v, **kw):
        counts[v] += 1
        return {'decision': 'queued', 'reason':'fixture'}
    g.Runner(tmp_path, dispatch=reply, gate=closed).tick(one() * 10)
    assert counts == dict.fromkeys(g.VENDORS, 1)


def test_panel_effort_and_names(tmp_path):
    runner = g.Runner(tmp_path, dispatch=reply, gate=gate, model_names=('unusualcontender',))
    runner.panel.judges['codex'] = 'custom-low'
    assert runner.judge_request('codex', task(), 'answer')['effort'] == 'low'
    assert 'unusualcontender' not in runner.panel.prompt({}, ['unusualcontender'])


def test_shim_completion():
    text = Path(g.__file__).with_name('run-gauntlet.ps1').read_text()
    assert text.index('Complete-BenchDispatch') > text.index('Invoke-BenchDispatchCall')
    assert '-Response $response' in text


def test_naive_stale_boundary():
    boundary = NOW - timedelta(weeks=6)
    assert g.stale(boundary.replace(tzinfo=None).isoformat(), NOW)
    assert not g.stale((boundary + timedelta(microseconds=1)).isoformat(), NOW)


def test_tick_order_stale_and_ttft(tmp_path, monkeypatch):
    monkeypatch.setattr(g, 'grade_answer', lambda *a: {'status':'pass'})
    seen = []
    original_submit = g.ThreadPoolExecutor.submit
    def submit(pool, fn, item):
        seen.append(item['model'])
        return original_submit(pool, fn, item)
    monkeypatch.setattr(g.ThreadPoolExecutor, 'submit', submit)
    dispatch = reply
    q = []
    for name, extras in [('fresh', {'last_run': NOW.isoformat()}), ('old', {'last_run': (NOW-timedelta(weeks=7)).isoformat()}), ('never', {}), ('arrival', {'arrival': True})]:
        q += g.answer_queue(g.build_jobs([model(name, **extras)], ['a']), [task(grader='exact')])[:1]
    result = g.Runner(tmp_path, dispatch=dispatch, gate=gate).tick(q)
    assert seen == ['arrival', 'never', 'old', 'fresh']
    assert set(result['stale_standings']) == {'arrival', 'never', 'old'}
    assert all(c['time_to_first_token_ms'] is None for c in result['calls'])


def test_judges_dispatch_before_answers(tmp_path, monkeypatch):
    q = one()
    g.Runner(tmp_path, dispatch=reply, gate=lambda v, **kw: {'decision': 'start' if v == 'claude' else 'queued', 'reason':'fixture'}).tick(q)
    order = []
    original_submit = g.ThreadPoolExecutor.submit
    def submit(pool, fn, item):
        order.append(item['purpose'])
        return original_submit(pool, fn, item)
    monkeypatch.setattr(g.ThreadPoolExecutor, 'submit', submit)
    dispatch = reply
    monkeypatch.setattr(g, 'grade_answer', lambda *a: {'status':'pass'})
    g.Runner(tmp_path, dispatch=dispatch, gate=gate).tick(one('codex', 'exact'))
    assert order[:2] == ['judge', 'answer']


def test_plan_saved_before_dispatch(tmp_path):
    observed = []
    def dispatch(r):
        saved = tmp_path / 'queue.json'
        observed.append(len(json.loads(saved.read_text())['queue']) if saved.exists() else 0)
        return reply(r)
    q = one()
    g.Runner(tmp_path, dispatch=dispatch, gate=gate).tick(q)
    assert observed[0] == len(q)


def test_grading_failure_keeps_results_without_spend(tmp_path, monkeypatch):
    def fail(*a, **kw):
        raise ValueError('grading fixture')
    monkeypatch.setattr(g.JudgePanel, 'grade', fail)
    runner = g.Runner(tmp_path, dispatch=reply, gate=gate)
    result = runner.tick(one())
    assert len([o for o in result['outcomes'] if o.get('failure_category') == 'grading']) == 1
    groups = json.loads((tmp_path / 'queue.json').read_text())['judgments']
    assert all(len(a['results']) == 1 for a in groups.values())
    assert runner.tick()['calls'] == []
    assert runner.tick()['outcomes'] == []


def test_gate_exception_drains_completed_calls(tmp_path, monkeypatch):
    monkeypatch.setattr(g, 'grade_answer', lambda *a: {'status': 'pass'})
    count = 0
    started = threading.Event()
    release = threading.Event()
    dispatch_count = 0
    dispatch_lock = threading.Lock()
    def broken(v, **kw):
        nonlocal count
        count += 1
        if count > 3:
            assert started.wait(5)
            release.set()
            raise RuntimeError('gate fixture')
        return gate(v, **kw)
    def dispatch(r):
        nonlocal dispatch_count
        with dispatch_lock:
            dispatch_count += 1
            second = dispatch_count == 2
        if second:
            started.set()
            assert release.wait(5)
        else:
            assert started.wait(5)
        return reply(r)
    with pytest.raises(RuntimeError, match='gate fixture'):
        g.Runner(tmp_path, dispatch=dispatch, gate=broken).tick(one(grader='exact') * 3)
    saved = json.loads((tmp_path / 'queue.json').read_text())
    assert len(saved['queue']) == 1
    report = json.loads(next(tmp_path.glob('runs/*/report.json')).read_text())
    assert len(report['calls']) == 2


def test_google_unreadable_judging_and_versions(tmp_path):
    def blocked(v, **kw):
        return {'decision': 'queued', 'reason': 'allowance_unreadable'} if v == 'google' else gate(v, **kw)
    runner = g.Runner(tmp_path, dispatch=lambda r: {**reply(r), 'cli_version': 'fixture-1'}, gate=blocked)
    result = runner.tick(one())
    assert result['queued'] == 0
    assert [c['vendor'] for c in result['calls']] == ['claude', 'codex']
    assert result['outcomes'][0]['grade']['single_judge'] is True
    assert result['outcomes'][0]['grade']['score'] == 1
    assert all(c['cli_version'] == 'fixture-1' for c in result['calls'])
    assert result['calibration'] == {}
    assert runner.tick()['calls'] == []


def test_completion_lock_and_timeout():
    shim = Path(g.__file__).with_name('run-gauntlet.ps1').read_text()
    assert '[IO.FileShare]::None' in shim
    assert 'finally { $completionLock.Dispose() }' in shim
    assert 'TimeoutStartSec=' in Path(g.__file__).with_name('systemd').joinpath('bench-gauntlet.service').read_text()


def test_completion_lock_serializes_processes(tmp_path):
    shim = Path(g.__file__).with_name('run-gauntlet.ps1').read_text()
    block = shim[shim.index('    $lockPath ='):shim.index("\n}\nif (-not $StateDir)")]
    # Execute only the lock/completion block with a fake completion writer.
    script = tmp_path / 'lock-fixture.ps1'
    script.write_text('''param($Root, $Vendor)
$ErrorActionPreference = 'Stop'
$request = @{ completion_lock_dir = $Root }
$response = @{}
function Complete-BenchDispatch {
    param($Request, $Response, $Limits, $Diagnosis)
    $path = Join-Path $Root 'blocks.json'
    $data = if (Test-Path $path) { Get-Content $path -Raw | ConvertFrom-Json -AsHashtable } else { @{} }
    Start-Sleep -Milliseconds 200
    $data[$Vendor] = $true
    $data | ConvertTo-Json | Set-Content $path
}
''' + block)
    outputs = [tmp_path / f'{v}.out' for v in ('claude', 'codex')]
    handles = [p.open('w') for p in outputs]
    try:
        processes = [subprocess.Popen(['pwsh', '-NoProfile', '-File', str(script), str(tmp_path), v],
                                      stdout=h, stderr=h) for v, h in zip(('claude', 'codex'), handles)]
        assert [p.wait(timeout=20) for p in processes] == [0, 0]
    finally:
        for h in handles:
            h.close()
    assert json.loads((tmp_path / 'blocks.json').read_text()) == {'claude': True, 'codex': True}


def test_no_own_vendor_calibration(tmp_path, monkeypatch):
    def fail(*args):
        raise AssertionError('own-vendor calibration must stay suspended')
    monkeypatch.setattr(g.JudgePanel, 'calibrate', fail)
    report = g.Runner(tmp_path, dispatch=reply, gate=gate).tick(one())
    assert report['calibration'] == {}
    assert json.loads(next(tmp_path.glob('runs/*/report.json')).read_text()) == report


def test_google_unreadable_preserves_auto_results(tmp_path, monkeypatch):
    monkeypatch.setattr(g, 'grade_answer', lambda *a: {'status': 'pass'})
    def blocked(v, **kw):
        return {'decision': 'queued', 'reason': 'allowance_unreadable'} if v == 'google' else gate(v, **kw)
    runner = g.Runner(tmp_path, dispatch=reply, gate=blocked)
    report = runner.tick(one() + one(grader='exact'))
    assert len(report['calls']) == 3
    assert Counter(c['role'] for c in report['calls']) == {'answer': 2, 'judge': 1}
    assert len(report['outcomes']) == 2
    assert report['calibration'] == {}
    runner.gate = gate
    assert runner.tick()['calls'] == []


def test_completion_lock_timeout_preserves_paid_answer(tmp_path):
    shim = Path(g.__file__).with_name('run-gauntlet.ps1').read_text()
    block = shim[shim.index('    $lockPath ='):shim.index("\n}\nif (-not $StateDir)")]
    block = block.replace('AddSeconds(300)', 'AddSeconds(-1)').replace('AddSeconds(60)', 'AddSeconds(-1)')
    script = tmp_path / 'timeout.ps1'
    script.write_text('''param($Root)
$ErrorActionPreference='Stop'
$request=@{completion_lock_dir=$Root}
$response=@{status='ok';answer='paid answer'}
$held=[IO.File]::Open((Join-Path $Root 'completion.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
''' + block)
    result = subprocess.run(['pwsh', '-NoProfile', '-File', str(script), str(tmp_path)], capture_output=True, text=True, timeout=15)
    assert result.returncode == 0, result.stderr
    response = json.loads(result.stdout)
    assert response['answer'] == 'paid answer' and response['status'] == 'ok'
    assert response['completion_failure']['failure_category'] == 'completion_lock_timeout'


def test_batch_deadline_matches_service(tmp_path, monkeypatch):
    ticks = iter([0, 18 * 3600])
    monkeypatch.setattr(g.time, 'monotonic', lambda: next(ticks))
    report = g.Runner(tmp_path, dispatch=reply, gate=gate).tick(one())
    assert report['calls'] == [] and report['queued'] == 1
    unit = Path(g.__file__).with_name('systemd').joinpath('bench-gauntlet.service').read_text()
    assert 'TimeoutStartSec=19h' in unit
    assert 'timeout=600' in Path(g.__file__).read_text()


def test_main_prices_and_approval_filter(tmp_path, monkeypatch):
    import sys
    plan = tmp_path / 'plan.json'
    plan.write_text(json.dumps({'models': [{'model': 'm', 'vendor': 'codex', 'effort': 'low'}],
                                'categories': ['a'], 'tasks': [task(), {**task(), 'id': 'unapproved'}]}))
    monkeypatch.setattr(g, 'scoreable_tasks', lambda *args: ['a'])
    captured = {}
    class FakeRunner:
        def __init__(self, state, **kwargs):
            captured.update(kwargs)
        def tick(self, queue):
            captured['queue'] = queue
    monkeypatch.setattr(g, 'Runner', FakeRunner)
    monkeypatch.setattr(sys, 'argv', ['gauntlet', '--state', str(tmp_path / 'state'), '--plan', str(plan)])
    g.main()
    assert captured['prices']['models']
    assert {i['task']['id'] for i in captured['queue']} == {'a'}


def test_call_log_version_and_content_hash(tmp_path):
    from task_versions import task_version
    report = g.Runner(tmp_path, dispatch=lambda r: {'status': 'ok', 'answer': 'x', 'cli_version': 'fake-1'},
                      gate=gate).tick(g.answer_queue(g.build_jobs([{'model': 'm', 'vendor': 'codex', 'effort': 'low'}], ['a']), [task()]))
    lines = [json.loads(line) for path in tmp_path.glob('runs/*/per-calls.jsonl') for line in path.read_text().splitlines()]
    assert lines and all(row['cli_version'] == 'fake-1' for row in lines)
    assert all(row['task_version'] == task_version(Path(task()['path'])) for row in lines)


@pytest.mark.parametrize('vendor', ['claude', 'codex'])
def test_single_judge_durable_ledger_with_google_unreadable(tmp_path, vendor):
    def window(v, **kw):
        return decide(v, running=kw['running'], now=NOW, reader=lambda name: {
            'vendor': name, 'left_percent': None if name == 'google' else 30,
            'observed_at_utc': NOW.isoformat(),
            'resets_at_utc': (NOW + timedelta(hours=3)).isoformat()})
    queue = one(vendor)
    queue[0]['anchor'] = True  # Even legacy anchor flags cannot request own-vendor judging.
    report = g.Runner(tmp_path, dispatch=reply, gate=window).tick(queue)
    other = ({'claude', 'codex'} - {vendor}).pop()
    assert report['queued'] == 0
    assert [c['vendor'] for c in report['calls']] == [vendor, other]
    grade = report['outcomes'][0]['grade']
    assert grade['single_judge'] is True and grade['judges'] == {other: 1}
    assert grade['score'] == 1 and grade['passed']
    ledger = [json.loads(line) for line in next(tmp_path.glob('runs/*/per-calls.jsonl')).read_text().splitlines()]
    assert [r for r in ledger if r['role'] == 'judge'][0]['single_judge'] is True
    assert ledger == report['calls']


@pytest.mark.parametrize('vendor', ['claude', 'codex'])
@pytest.mark.parametrize('guard', ['outside_window', 'vendor_blocked', 'safety_margin',
                                  'below_start_threshold', 'stale_reading', 'reset_expired',
                                  'reset_unreadable', 'allowance_unreadable'])
def test_judge_window_guards_and_resume(tmp_path, vendor, guard):
    other = ({'claude', 'codex'} - {vendor}).pop()
    def window(v, **kw):
        reading = {'vendor': v, 'left_percent': 30,
                   'observed_at_utc': NOW.isoformat(),
                   'resets_at_utc': (NOW + timedelta(hours=3)).isoformat()}
        if v == 'google':
            reading['left_percent'] = None
        if v == other:
            reading.update({
                'outside_window': {'resets_at_utc': (NOW + timedelta(hours=19)).isoformat()},
                'vendor_blocked': {'blocked': True},
                'safety_margin': {'left_percent': 7},
                'below_start_threshold': {'left_percent': 15},
                'stale_reading': {'observed_at_utc': (NOW - timedelta(hours=3)).isoformat()},
                'reset_expired': {'resets_at_utc': NOW.isoformat()},
                'reset_unreadable': {'resets_at_utc': None},
                'allowance_unreadable': {'left_percent': None},
            }[guard])
        result = decide(v, running=kw['running'], now=NOW, reader=lambda _: reading)
        if v == other:
            assert result['reason'] == guard
        return result
    runner = g.Runner(tmp_path, dispatch=reply, gate=window)
    report = runner.tick(one(vendor))
    assert [c['vendor'] for c in report['calls']] == [vendor]
    assert report['queued'] == 1 and report['outcomes'] == []
    runner.gate = gate
    resumed = runner.tick()
    assert [c['vendor'] for c in resumed['calls']] == [other]
    assert resumed['queued'] == 0 and resumed['outcomes'][0]['grade']['single_judge']


@pytest.mark.parametrize('grader', ['rubric', 'judged'])
def test_neon_restricted_in_new_and_saved_queue(tmp_path, grader):
    assert one('google', grader) == []
    legacy = {**one()[0], 'vendor': 'google', 'model': 'gemini-4-neon-xhigh',
              'task': task(grader=grader)}
    saved = {'queue': [legacy], 'stale_since': {}, 'judgments': {}}
    (tmp_path / 'queue.json').write_text(json.dumps(saved))
    report = g.Runner(tmp_path, dispatch=reply, gate=gate).tick()
    assert report['calls'] == [] and report['queued'] == 0


def test_neon_automatic_grading_only(tmp_path, monkeypatch):
    monkeypatch.setattr(g, 'grade_answer', lambda *a: {'status': 'pass'})
    report = g.Runner(tmp_path, dispatch=reply, gate=gate).tick(one('google', 'exact'))
    assert [(c['vendor'], c['role']) for c in report['calls']] == [('google', 'answer')]
    assert report['outcomes'][0]['grade']['status'] == 'pass'


def test_legacy_judge_queue_excludes_google_and_own_vendor(tmp_path):
    item = one()[0]
    group = {'vendor': 'claude', 'answer': 'paid answer', 'task': item['task'],
             'anchor': True, 'expected': list(g.VENDORS), 'results': {}}
    saved = {'queue': [{**item, 'purpose': 'judge', 'vendor': v, 'model': 'legacy'} for v in g.VENDORS],
             'stale_since': {}, 'judgments': {item['answer_id']: group}}
    (tmp_path / 'queue.json').write_text(json.dumps(saved))
    report = g.Runner(tmp_path, dispatch=reply, gate=gate).tick()
    assert [c['vendor'] for c in report['calls']] == ['codex']
    assert report['outcomes'][0]['grade']['single_judge'] is True
    assert report['queued'] == 0


@pytest.mark.parametrize('vendor', ['claude', 'codex'])
@pytest.mark.parametrize('score', [0, 1])
@pytest.mark.parametrize('probe', [False, True])
def test_resume_grades_satisfied_legacy_judgment(tmp_path, vendor, score, probe):
    from ranking import gauntlet_grades
    item = one(vendor)[0]
    other = ({'claude', 'codex'} - {vendor}).pop()
    identity = dict(model=item['model'], effort=item['effort'], task_id='a',
                    task_version='paid-task-version', rep=2)
    group = {'vendor': vendor, 'answer': 'paid answer', 'task': item['task'],
             'expected': list(g.VENDORS), 'status': 'paused', 'identity': identity,
             'results': {other: {'status': 'ok', 'answer': json.dumps({'scores': {'a': score}})},
                         vendor: reply({})}}
    # Include a duplicate paid judge, own-vendor and Google work from older queues.
    saved = {'queue': [{**item, 'purpose': 'judge', 'vendor': v, 'probe': probe}
                       for v in g.VENDORS], 'stale_since': {},
             'judgments': {item['answer_id']: group}}
    (tmp_path / 'queue.json').write_text(json.dumps(saved))
    def no_dispatch(request):
        pytest.fail('Satisfied legacy judgment must not spend another call')
    runner = g.Runner(tmp_path, dispatch=no_dispatch, gate=gate)
    report = runner.tick()
    assert report['calls'] == [] and report['queued'] == 0
    outcome, = report['outcomes']
    assert outcome['answer_id'] == item['answer_id']
    assert outcome['identity'] == identity and outcome['probe'] is probe
    assert outcome['rubric_threshold'] == .5
    assert outcome['grade']['passed'] is bool(score)
    assert outcome['grade']['single_judge'] is True
    assert outcome['grade']['judges'] == {other: score}
    assert outcome['grade']['advisory'] is True
    assert gauntlet_grades(report) == ([] if probe else [
        {**identity, 'grader_pass': bool(score), 'single_judge': True}])
    persisted = json.loads((tmp_path / 'queue.json').read_text())
    assert persisted['judgments'] == {} and persisted['queue'] == []
    assert json.loads(next(tmp_path.glob('runs/*/report.json')).read_text()) == report
    assert runner.tick()['outcomes'] == []


@pytest.mark.parametrize('residue', ['google-rubric', 'google-judged', 'completed-anchor'])
def test_resume_removes_retired_judgments_and_queue_entries(tmp_path, residue):
    retired = one()[0]
    vendor = 'claude' if residue == 'completed-anchor' else 'google'
    group = {'vendor': vendor, 'answer': 'old answer',
             'task': task(grader='judged' if residue == 'google-judged' else 'rubric'),
             'anchor': True, 'status': 'complete' if residue == 'completed-anchor' else 'paused',
             'expected': list(g.VENDORS), 'results': {v: reply({}) for v in g.VENDORS}}
    # Keep unrelated legitimate work to prove queue cleanup is selective.
    live = one('codex')[0]
    live_group = {'vendor': 'codex', 'answer': 'paid answer', 'task': live['task'],
                  'expected': list(g.VENDORS), 'results': {}}
    saved = {'queue': [{**retired, 'purpose': 'judge', 'vendor': v} for v in g.VENDORS]
                      + [{**live, 'purpose': 'judge', 'vendor': 'claude'}],
             'stale_since': {}, 'judgments': {retired['answer_id']: group, live['answer_id']: live_group}}
    (tmp_path / 'queue.json').write_text(json.dumps(saved))
    runner = g.Runner(tmp_path, dispatch=reply,
                      gate=lambda v, **kw: {'decision': 'queued', 'reason': 'fixture'})
    report = runner.tick()
    assert report['calls'] == [] and report['outcomes'] == [] and report['queued'] == 1
    persisted = json.loads((tmp_path / 'queue.json').read_text())
    assert set(persisted['judgments']) == {live['answer_id']}
    assert [i['answer_id'] for i in persisted['queue']] == [live['answer_id']]
    runner.gate = gate
    resumed = runner.tick()
    assert [c['vendor'] for c in resumed['calls']] == ['claude']
    assert resumed['outcomes'][0]['answer_id'] == live['answer_id']
    assert resumed['queued'] == 0
