from __future__ import annotations

import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import threading
from urllib.parse import urlencode

import pytest

BENCH = Path(__file__).resolve().parents[1] / 'bench'
sys.path.insert(0, str(BENCH))
import review
import bench_engine as engine


@pytest.fixture
def bank(tmp_path):
    tasks = tmp_path / 'candidate/tasks'
    private = tmp_path / 'live/bench-private-bank'
    ignore = shutil.ignore_patterns(*review.IGNORED)
    shutil.copytree(BENCH / 'tasks/mechanical-rename-sweep', tasks / 'mechanical-rename-sweep', ignore=ignore)
    shutil.copytree(BENCH / 'tasks/mechanical-extract-table', private / 'mechanical-extract-table', ignore=ignore)
    state = tmp_path / 'live/state/bench'
    page = review.Review(tasks, state)
    approval = page.refresh()
    page.choose(page.ids[0], 'approved', approval['task_bank_sha256'])
    digest = review.bank_hash(tasks, private)
    review.freeze_bank(tasks, state, digest, 'Retain partial review')
    return tasks, state, private, page, digest


def snapshot(state):
    return {p.relative_to(state).as_posix(): p.read_bytes() for p in state.rglob('*') if p.is_file()}


@pytest.mark.parametrize('private_input', [False, True])
@pytest.mark.parametrize('mutation', ['add', 'delete', 'rename', 'content'])
def test_mutation_refuses_every_entry_and_preserves_partial_review(bank, private_input, mutation):
    tasks, state, private, page, digest = bank
    root = private if private_input else tasks
    target = next(root.glob('*/task.json'))  # deletion also makes task parsing fail
    changed = ('private/' if private_input else '') + target.relative_to(root).as_posix()
    before = snapshot(state)
    if mutation == 'add':
        target = target.parent / 'added.txt'
        target.write_text('new input')
        changed = changed.replace('task.json', 'added.txt')
    elif mutation == 'delete':
        target.unlink()
    elif mutation == 'rename':
        target.rename(target.with_name('renamed.json'))
    else:
        target.write_text('invalid JSON content')
    for action in (lambda: review.check_freeze(tasks, state), lambda: page.refresh(),
                   lambda: page.save({}), lambda: review.Review(tasks, state)):
        with pytest.raises(review.FreezeRefusal, match=re.escape(changed)):
            action()
        assert snapshot(state) == before
    dispatched = []
    with pytest.raises(review.FreezeRefusal, match=re.escape(changed)):
        engine.run_bench(tasks=tasks, state_dir=state.parent, config={},
                         job='coder', dispatch=lambda request: dispatched.append(request))
    assert dispatched == [] and snapshot(state) == before


def test_default_bank_mutation_refuses_before_inner_or_dispatch(bank, monkeypatch):
    tasks, state, _, _, _ = bank
    monkeypatch.setattr(engine, 'TASKS', tasks)
    entered = []
    dispatched = []

    def inner(**arguments):
        entered.append(arguments)
        pytest.fail('Frozen bank must be checked before inner bench execution')

    monkeypatch.setattr(engine, '_run_bench', inner)
    target = next(tasks.glob('*/prompt.md'))
    target.write_text('Changed default bank prompt')
    before = snapshot(state.parent)
    with pytest.raises(review.FreezeRefusal, match=re.escape(target.relative_to(tasks).as_posix())):
        engine.run_bench(state_dir=state.parent, config={}, job='coder',
                         dispatch=lambda request: dispatched.append(request))
    assert entered == []
    assert dispatched == []
    assert snapshot(state.parent) == before


def test_hash_and_ignored_cache_unchanged(bank):
    tasks, state, private, page, digest = bank
    independent = hashlib.sha256()
    for root, prefix in ((tasks, ''), (private, 'private/')):
        for path in review.bank_files(root):
            name, data = (prefix + path.relative_to(root).as_posix()).encode(), path.read_bytes()
            independent.update(len(name).to_bytes(8, 'big') + name)
            independent.update(len(data).to_bytes(8, 'big') + data)
    assert digest == independent.hexdigest()
    for root in (tasks, private):
        for ignored in review.IGNORED:
            cache = root / ignored
            cache.mkdir()
            (cache / 'noise').write_text('ignored')
    review.check_freeze(tasks, state)
    assert review.bank_hash(tasks, private) == digest
    assert page.refresh()['tasks'][page.ids[0]] == 'approved'


@pytest.mark.parametrize('private_input', [False, True])
def test_unreadable_input(bank, monkeypatch, private_input):
    tasks, state, private, _, _ = bank
    target = next((private if private_input else tasks).glob('*/task.json'))
    original = Path.read_bytes
    before = snapshot(state)
    def read(path):
        if path == target:
            raise PermissionError('unreadable fixture')
        return original(path)
    monkeypatch.setattr(Path, 'read_bytes', read)
    with pytest.raises(review.FreezeRefusal, match='unreadable .*task.json'):
        review.check_freeze(tasks, state)
    assert snapshot(state) == before


@pytest.mark.parametrize('corrupt', ['{', '[]', '{"schema_version":2}', 'null'])
def test_corrupt_marker_closed(bank, corrupt):
    tasks, state, _, page, _ = bank
    (state / 'bank-freeze.json').write_text(corrupt)
    before = snapshot(state)
    with pytest.raises(review.FreezeRefusal, match='corrupt marker'):
        page.refresh()
    assert snapshot(state) == before


@pytest.mark.parametrize('stale', ['aggregate', 'hash', 'missing', 'extra', 'empty'])
def test_stale_approved_flag_never_bypasses(bank, stale):
    tasks, state, _, _, _ = bank
    path = state / 'golden-approval.json'
    approval = json.loads(path.read_text())
    approval['approved'] = True
    if stale != 'aggregate':
        approval['tasks'] = dict.fromkeys(approval['tasks'], 'approved')
    if stale == 'hash':
        approval['task_bank_sha256'] = '0' * 64
    elif stale == 'missing':
        approval['tasks'].pop(next(iter(approval['tasks'])))
    elif stale == 'extra':
        approval['tasks']['not-a-task'] = 'approved'
    elif stale == 'empty':
        approval['tasks'] = {}
    path.write_text(json.dumps(approval))
    next(tasks.glob('*/task.json')).unlink()
    before = snapshot(state)
    with pytest.raises(review.FreezeRefusal, match='task.json'):
        review.check_freeze(tasks, state)
    assert snapshot(state) == before


@pytest.mark.parametrize('fully_approved', [False, True])
def test_explicit_unfreeze_or_full_approval_permits_existing_reset(bank, fully_approved):
    tasks, state, _, page, digest = bank
    if fully_approved:
        for task_id in page.ids:
            page.choose(task_id, 'approved', digest)
    else:
        (state / 'bank-freeze.json').unlink()
    marker = (state / 'bank-freeze.json').read_bytes() if fully_approved else None
    next(tasks.glob('*/prompt.md')).write_text('Changed prompt')
    value = page.refresh()
    assert not value['approved'] and set(value['tasks'].values()) == {'pending'}
    if fully_approved:
        assert (state / 'bank-freeze.json').read_bytes() == marker


def cli(tasks, state, *args):
    return subprocess.run([sys.executable, str(BENCH / 'review.py'), '--tasks', str(tasks),
                           '--state', str(state), *args], capture_output=True, text=True)


def test_cli_expected_hash_and_deliberate_unfreeze(bank):
    tasks, state, _, _, digest = bank
    (state / 'bank-freeze.json').unlink()
    before = snapshot(state)
    result = cli(tasks, state, '--bank-freeze', 'freeze', '--expected-hash', digest[:8], '--reason', 'test')
    assert result.returncode != 0 and 'mismatch' in result.stderr
    assert snapshot(state) == before
    assert cli(tasks, state, '--bank-freeze', 'freeze', '--expected-hash', digest, '--reason', 'test').returncode == 0
    frozen = snapshot(state)
    assert cli(tasks, state, '--bank-freeze', 'unfreeze', '--reason', 'test').returncode != 0
    assert snapshot(state) == frozen
    assert cli(tasks, state, '--bank-freeze', 'unfreeze', '--confirm-unfreeze', '--reason', 'test').returncode == 0
    assert not (state / 'bank-freeze.json').exists()


def test_http_409_and_static_preview(bank):
    tasks, state, _, page, _ = bank
    server = review.create_server(tasks, state)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    def request(method='GET', body=None):
        conn = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=5)
        try:
            conn.request(method, '/' if method == 'GET' else '/choice', body,
                         {'Content-Type': 'application/x-www-form-urlencoded'})
            response = conn.getresponse()
            return response.status, response.read().decode()
        finally:
            conn.close()
    try:
        status, html = request()
        assert status == 200 and f'http://127.0.0.1:{server.server_port}/' in html
        assert html.index('choices save automatically') < html.index('<h1>')
        assert '<fieldset disabled>' not in html
        static = page.artifact_path.read_text()
        assert 'this file cannot save' in static and '<fieldset disabled>' in static
        fields = dict(re.findall(r'name="(csrf|bank_hash)" value="([^"]+)"', html))
        fields.update(task_id=page.ids[0], choice='approved')
        next(tasks.glob('*/task.json')).unlink()
        before = snapshot(state)
        for method, body in [('GET', None), ('POST', urlencode(fields))]:
            status, html = request(method, body)
            assert status == 409 and 'Bank freeze:' in html and 'task.json' in html
            assert snapshot(state) == before
    finally:
        server.shutdown()
        thread.join()
        server.server_close()


def test_gate_candidate_tasks_against_live_marker_and_clone_noop(bank):
    tasks, state, _, _, _ = bank
    env = dict(os.environ, DT_MODEL_ROUTER_STATE=str(state.parent), DANNY_SKILLS_TEST_PYTHON=sys.executable)
    command = ['pwsh', '-NoProfile', '-File', str(BENCH / 'check-bank-freeze.ps1'), '-Tasks', str(tasks)]
    assert subprocess.run(command, env=env, capture_output=True).returncode == 0
    next(tasks.glob('*/prompt.md')).write_text('candidate-only task change')
    before = snapshot(state)
    result = subprocess.run(command, env=env, capture_output=True, text=True)
    assert result.returncode != 0 and 'prompt.md' in result.stdout + result.stderr
    assert snapshot(state) == before
    env['DT_MODEL_ROUTER_STATE'] = str(state.parent / 'absent-clone')
    assert subprocess.run(command, env=env, capture_output=True).returncode == 0


def test_ipc_refuses_before_schema_or_dispatch(bank):
    tasks, state, _, _, _ = bank
    next(tasks.glob('*/task.json')).unlink()
    before = snapshot(state)
    result = subprocess.run([sys.executable, str(BENCH / 'bench_engine.py')],
                            input=json.dumps(dict(tasks=str(tasks), state_dir=str(state.parent),
                                                  schema_command=['must-not-execute'])) + '\n',
                            capture_output=True, text=True)
    assert result.returncode != 0 and 'Bank freeze:' in result.stderr
    assert result.stdout == '' and snapshot(state) == before


def test_powershell_runner_refuses_before_invoker(bank):
    tasks, state, _, _, _ = bank
    next(tasks.glob('*/task.json')).unlink()
    before = snapshot(state)
    quote = lambda path: "'" + str(path).replace("'", "''") + "'"
    command = (f". {quote(BENCH / 'run-bench.ps1')}; "
               f"Invoke-RouterBench -StateDir {quote(state.parent)} -Tasks {quote(tasks)} "
               "-Job coder -Candidate gpt-test -Incumbent claude-test "
               "-CliInvoker { throw 'DISPATCHER_WAS_CALLED' }")
    env = dict(os.environ, PATH=str(Path(sys.executable).parent) + os.pathsep + os.environ['PATH'],
               PYTHONDONTWRITEBYTECODE='1', NO_COLOR='1')
    result = subprocess.run(['pwsh', '-NoProfile', '-Command', command], env=env,
                            capture_output=True, text=True)
    assert result.returncode != 0
    assert 'Bank freeze:' in result.stdout + result.stderr
    assert 'DISPATCHER_WAS_CALLED' not in result.stdout + result.stderr
    assert snapshot(state) == before


def test_gate_step_always_selected():
    repo = BENCH.parents[2]
    command = (f". '{repo}/scripts/run-gate.ps1'; "
               "@(Select-GateSteps -ChangedPaths @('skills/dt-plan/SKILL.md')).Name | ConvertTo-Json")
    result = subprocess.run(['pwsh', '-NoProfile', '-Command', command], capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    assert 'bench-bank-freeze' in json.loads(result.stdout)
