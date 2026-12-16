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
    assert len(jobs) == 8
    assert [j['model'] for j in jobs] == ['new'] * 4 + ['old'] * 2 + ['fresh'] * 2
    assert sum(j['probe'] for j in jobs) == 2
    assert g.stale(models[1]['last_run'], NOW)
    assert not g.stale(models[0]['last_run'], NOW)
    queue = g.answer_queue(jobs, [task('a'), task('b')])
    assert len(queue) == 24
    assert len({i['answer_id'] for i in queue}) == 24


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
