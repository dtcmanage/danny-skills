"""Threshold and vendor isolation checks without live quota calls."""
from datetime import datetime, timedelta, timezone
import json
import os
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
            'resets_at_utc': (NOW + timedelta(hours=hours)).isoformat(), 'blocked': False,
            'observed_at_utc': NOW.isoformat()}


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


@pytest.mark.parametrize('vendor', ['codex', 'claude'])
def test_reader_command_and_json(monkeypatch, vendor):
    calls = []
    def run(command, **kwargs):
        calls.append((command, kwargs))
        return subprocess.CompletedProcess(command, 0, json.dumps(reading(vendor)), '')
    monkeypatch.setattr(window.subprocess, 'run', run)
    assert window.read_limits(vendor) == reading(vendor)
    command, options = calls[0]
    assert command == ['pwsh', '-NoProfile', '-File', str(window.LIMITS_SCRIPT), '-Vendor', vendor, '-Json', '-Weekly']
    assert options == dict(check=True, capture_output=True, text=True, timeout=60)


@pytest.mark.parametrize('running', [False, True])
@pytest.mark.parametrize('value', [None, '', 'bad', 123, '2026-12-16T11:00:00',
                                   '2026-12-16T09:59:59.9999999+00:00'])
def test_stale_or_unparseable_observation_queues(value, running):
    data = {**reading(), 'observed_at_utc': value}
    assert window.decide('codex', now=NOW, running=running, reader=lambda v: data) == {
        'vendor': 'codex', 'decision': 'queued', 'reason': 'stale_reading'}


@pytest.mark.parametrize('running', [False, True])
def test_missing_observation_queues(running):
    data = reading()
    del data['observed_at_utc']
    assert window.decide('codex', now=NOW, running=running,
                         reader=lambda v: data)['reason'] == 'stale_reading'


@pytest.mark.parametrize('observed', ['2026-12-16T10:00:00.0000000+00:00',
                                      '2026-12-16T05:00:00-05:00',
                                      '2026-12-16T11:59:59Z'])
def test_observation_at_most_two_hours_old(observed):
    data = {**reading(), 'observed_at_utc': observed}
    assert window.decide('codex', now=NOW, reader=lambda v: data)['decision'] == 'start'


@pytest.fixture
def real_cli_record():
    # CLI's Claude record layout, including PowerShell's seven fractional digits.
    return json.loads('''{"vendor":"claude","blocked":false,"reason":null,
        "used_percent":67.0,"left_percent":33.0,"usage":"67% used / 33% left",
        "resets_at_utc":"2026-12-16T13:00:00.0000000+00:00","session_percent":8.0,
        "observed_at_utc":"2026-12-16T11:59:00.1234567+00:00"}''')


def test_real_cli_record(real_cli_record):
    assert window.decide('claude', now=NOW, reader=lambda v: real_cli_record) == {
        'vendor': 'claude', 'decision': 'start', 'reason': 'spare_allowance'}


@pytest.mark.parametrize('weekly_used', [20, None])
def test_weekly_cli_excludes_newer_session_reading(tmp_path, weekly_used):
    state = tmp_path / 'state'
    (state / 'readings').mkdir(parents=True)
    sessions = tmp_path / 'sessions' / '2026' / '12' / '16'
    sessions.mkdir(parents=True)
    now = datetime.now(timezone.utc)
    reset = (now + timedelta(hours=1)).isoformat()
    observed = now.isoformat()
    primary = dict(used_percent=60, window_minutes=300,
                   resets_at=int((now + timedelta(hours=1)).timestamp()))
    secondary = (dict(used_percent=weekly_used, window_minutes=10080,
                      resets_at=int((now + timedelta(hours=10)).timestamp()))
                 if weekly_used is not None else None)
    row = dict(timestamp=observed, type='event_msg', payload=dict(type='token_count',
               rate_limits=dict(primary=primary, secondary=secondary)))
    (sessions / 'rollout.jsonl').write_text(json.dumps(row) + '\n')
    (state / 'readings' / 'codex-live.json').write_text(json.dumps(dict(
        used_percent=60, resets_at_utc=reset,
        observed_at_utc=(now + timedelta(seconds=1)).isoformat())))
    env = dict(os.environ, DT_MODEL_ROUTER_STATE=str(state),
               DT_MODEL_ROUTER_CODEX_SESSIONS=str(tmp_path / 'sessions'),
               DT_MODEL_ROUTER_CLAUDE_CREDENTIALS=str(tmp_path / 'missing-credentials'))
    env.pop('DT_ROUTER_TEST_FAKE_CLI_ROOT', None)
    env.pop('DT_MODEL_ROUTER_CODEX_LIVE_COMMAND', None)
    command = ['pwsh', '-NoProfile', '-File', str(window.LIMITS_SCRIPT), '-Vendor', 'codex', '-Json']
    default = json.loads(subprocess.run(command, env=env, check=True,
                         capture_output=True, text=True, timeout=30).stdout)
    weekly = json.loads(subprocess.run(command + ['-Weekly'], env=env, check=True,
                        capture_output=True, text=True, timeout=30).stdout)
    assert default['used_percent'] == 60
    assert weekly['used_percent'] == weekly_used
    assert set(default) == set(weekly) == {
        'vendor', 'blocked', 'reason', 'used_percent', 'left_percent',
        'usage', 'resets_at_utc', 'observed_at_utc'}
    assert weekly['observed_at_utc'] == (None if weekly_used is None else
                                       now.strftime('%Y-%m-%dT%H:%M:%S.%f') + '0+00:00')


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
