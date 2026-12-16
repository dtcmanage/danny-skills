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
            'grader': grader, 'path': '/synthetic', 'rubric': {'lines': [{'id': 'a'}], 'threshold': .5}}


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
    assert len(answers) == 18 and len(judges) == 18
    assert all(r['model'] == g.JudgePanel(reply).judges[r['vendor']] for r in judges)
    assert all(r['task_id'] == 'a' for r in judges)
    assert len(result['outcomes']) == 18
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
        assert result['queued'] == 2
        saved = json.loads((tmp_path/'queue.json').read_text())
        assert len(saved['judgments']) == 1
        assert next(iter(saved['judgments'].values()))['status'] == 'paused'
        assert all(o['status'] == 'paused' for o in result['outcomes'])
    runner.dispatch = reply
    result = runner.tick()
    assert result['queued'] == 0
    assert result['outcomes'][0]['grade']['status'] == 'ok'
    assert not json.loads((tmp_path/'queue.json').read_text())['judgments']


@pytest.mark.parametrize('vendor', g.VENDORS)
def test_other_vendor_and_windows(tmp_path, vendor):
    runner = g.Runner(tmp_path, dispatch=reply, gate=lambda v, **kw: {'decision': 'start' if v == vendor else 'queued', 'reason': 'fixture'})
    result = runner.tick(one(vendor))
    assert [c['vendor'] for c in result['calls']] == [vendor]
    assert result['queued'] == 2
    saved = json.loads((tmp_path/'queue.json').read_text())
    assert {i['vendor'] for i in saved['queue']} == set(g.VENDORS) - {vendor}
    runner.gate = gate
    result = runner.tick()
    assert {c['vendor'] for c in result['calls']} == set(g.VENDORS) - {vendor}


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
    runner.panel.judges['google'] = 'custom-low'
    assert runner.judge_request('google', task(), 'answer')['effort'] == 'low'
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
    def dispatch(r):
        seen.append(r['model'])
        return reply(r)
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
    def dispatch(r):
        order.append(r['purpose'])
        return reply(r)
    monkeypatch.setattr(g, 'grade_answer', lambda *a: {'status':'pass'})
    g.Runner(tmp_path, dispatch=dispatch, gate=gate).tick(one('codex', 'exact'))
    assert order[:2] == ['judge', 'judge']
