"""Threshold and vendor isolation checks without live quota calls."""
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
import subprocess
import sys

import pytest

BENCH = Path(__file__).resolve().parents[1] / 'bench'
sys.path.insert(0, str(BENCH))
import spare_window as window

NOW = datetime(2026, 12, 16, 12, tzinfo=timezone.utc)


def reading(vendor='codex', left=20, hours=1):
    return {'vendor': vendor, 'left_percent': left,
            'resets_at_utc': (NOW + timedelta(hours=hours)).isoformat(), 'blocked': False}


@pytest.mark.parametrize('vendor', ['claude', 'codex', 'google'])
@pytest.mark.parametrize('left,idle,active', [
    (0, 'stop', 'stop'), (6.999, 'stop', 'stop'), (7, 'stop', 'stop'),
    (7.001, 'queued', 'continue'), (14.999, 'queued', 'continue'),
    (15, 'queued', 'continue'), (15.001, 'start', 'continue'), (100, 'start', 'continue'),
])
def test_allowance_edges(vendor, left, idle, active):
    for running, expected in [(False, idle), (True, active)]:
        result = window.decide(vendor, now=NOW, running=running,
                               reader=lambda v: reading(v, left=left))
        assert result['decision'] == expected
        assert result['vendor'] == vendor
        assert result['reason']


@pytest.mark.parametrize('hours,idle,active,reason', [
    (-0.001, 'queued', 'stop', 'reset_expired'),
    (0, 'queued', 'stop', 'reset_expired'),
    (0.000001, 'start', 'continue', None),
    (17.999999, 'start', 'continue', None),
    (18, 'queued', 'stop', 'outside_window'),
    (18.000001, 'queued', 'stop', 'outside_window'),
])
def test_reset_edges(hours, idle, active, reason):
    for running, expected in [(False, idle), (True, active)]:
        result = window.decide('codex', now=NOW, running=running,
                               reader=lambda v: reading(v, hours=hours))
        assert result['decision'] == expected
        if reason:
            assert result['reason'] == reason


@pytest.mark.parametrize('value', [None, '', 'bad', 123, '2026-12-16T13:00:00'])
@pytest.mark.parametrize('running', [False, True])
def test_unreadable_reset(value, running):
    data = reading()
    data['resets_at_utc'] = value
    assert window.decide('codex', now=NOW, running=running, reader=lambda v: data) == {
        'vendor': 'codex', 'decision': 'queued', 'reason': 'reset_unreadable'}


@pytest.mark.parametrize('field', ['left_percent', 'resets_at_utc'])
def test_missing_field(field):
    data = reading()
    del data[field]
    assert window.decide('codex', now=NOW, reader=lambda v: data)['decision'] == 'queued'


@pytest.mark.parametrize('left', [None, '20', True, -1, 101, float('nan'), float('inf')])
def test_unreadable_allowance(left):
    result = window.decide('codex', now=NOW, reader=lambda v: reading(v, left=left))
    assert result['decision'] == 'queued'
    assert result['reason'] == 'allowance_unreadable'


def test_google_does_not_launch_limits(monkeypatch):
    def forbidden(*args, **kwargs):
        pytest.fail('Google must not invoke unsupported live reader')
    monkeypatch.setattr(window.subprocess, 'run', forbidden)
    assert window.decide('google', now=NOW)['decision'] == 'queued'


@pytest.mark.parametrize('vendor', ['claude', 'codex'])
def test_only_requested_vendor_is_read(vendor):
    calls = []
    def reader(requested):
        calls.append(requested)
        return reading(requested)
    # Identical policy for an answer or a judge; neither inspects another vendor.
    assert window.decide(vendor, now=NOW, reader=reader)['decision'] == 'start'
    assert calls == [vendor]


@pytest.mark.parametrize('error', [OSError(), ValueError(), subprocess.TimeoutExpired('pwsh', 60),
                                   subprocess.CalledProcessError(1, 'pwsh')])
def test_reader_failure_queues(error):
    def reader(vendor):
        raise error
    assert window.decide('codex', now=NOW, reader=reader)['reason'] == 'reading_unavailable'


@pytest.mark.parametrize('data,reason', [
    (None, 'reading_unavailable'), ([], 'reading_unavailable'),
    (reading('claude'), 'vendor_mismatch'),
    ({**reading(), 'stale': True}, 'reading_unavailable'),
    ({**reading(), 'measurement': 'unavailable'}, 'reading_unavailable'),
])
def test_bad_reading(data, reason):
    assert window.decide('codex', now=NOW, reader=lambda v: data)['reason'] == reason


def test_block_and_timezones():
    data = {**reading(), 'blocked': True}
    assert window.decide('codex', now=NOW, reader=lambda v: data)['decision'] == 'queued'
    assert window.decide('codex', now=NOW, running=True, reader=lambda v: data)['decision'] == 'stop'
    data = {**reading(), 'resets_at_utc': '2026-12-16T08:00:00-05:00'}
    assert window.decide('codex', now=NOW, reader=lambda v: data)['decision'] == 'start'
    data['resets_at_utc'] = '2026-12-16T13:00:00.0000000Z'
    assert window.decide('codex', now=NOW, reader=lambda v: data)['decision'] == 'start'


def test_reader_command_and_json(monkeypatch):
    calls = []
    def run(command, **kwargs):
        calls.append((command, kwargs))
        return subprocess.CompletedProcess(command, 0, json.dumps(reading()), '')
    monkeypatch.setattr(window.subprocess, 'run', run)
    assert window.read_limits('codex') == reading()
    command, options = calls[0]
    assert command == ['pwsh', '-NoProfile', '-File', str(window.LIMITS_SCRIPT), '-Vendor', 'codex', '-Json']
    assert options == dict(check=True, capture_output=True, text=True, timeout=60)


def test_cli(monkeypatch, capsys):
    calls = []
    def decide(vendor, *, running):
        calls.append((vendor, running))
        return {'vendor': vendor, 'decision': 'continue', 'reason': 'within_window'}
    monkeypatch.setattr(window, 'decide', decide)
    assert window.main(['--vendor', 'claude', '--running', '--json']) == 0
    assert json.loads(capsys.readouterr().out)['decision'] == 'continue'
    assert calls == [('claude', True)]


def test_cli_entry_google():
    result = subprocess.run([sys.executable, str(BENCH / 'spare_window.py'),
                             '--vendor', 'google', '--json'],
                            check=True, capture_output=True, text=True, timeout=10)
    assert json.loads(result.stdout) == {
        'vendor': 'google', 'decision': 'queued', 'reason': 'allowance_unreadable'}
