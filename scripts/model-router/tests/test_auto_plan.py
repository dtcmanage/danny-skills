import json
import sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bench'))
from auto_plan import generate, complete
from gauntlet import Runner, answer_queue, build_jobs
import pytest


@pytest.fixture(autouse=True)
def _no_neon_cli(tmp_path, monkeypatch):
    monkeypatch.setenv('AGY_BINARY', str(tmp_path / 'no-agy'))


def test_plan(tmp_path):
    roster = {'jobs': {'coder': {'first': 'old', 'first_vendor': 'codex', 'first_effort': 'high'}}, 'category_jobs': {'math': 'coder'}}
    known = [{'id': 'new', 'lane': 'claude', 'status': 'known'}]
    (tmp_path / 'ledger.jsonl').write_text(json.dumps({'at_utc': '2026-01-01', 'candidate': {'model': 'old'}})+'\n')
    plan = generate(tmp_path, roster, known, [{'category': 'math'}])
    assert [m['model'] for m in plan['models']] == ['new', 'old']
    assert plan['models'][0]['arrival']
    assert plan['models'][0]['probe_efforts']
    assert not plan['models'][1]['arrival']
    assert not plan['models'][1]['probe_efforts']
    (tmp_path / 'community-scores.json').write_text(json.dumps({'records': [{'model': 'new', 'category': 'math', 'sources': [{'raw_score': 60, 'public_leader_score': 90}]}, {'model': 'old', 'category': 'math', 'sources': [{'raw_score': 60, 'public_leader_score': 90}]}]}))
    plan = generate(tmp_path, roster, known, [{'category': 'math'}])
    assert plan['models'][0]['categories'] == []
    assert plan['models'][1]['categories'] == ['math']


def test_completeness(tmp_path):
    plan = {'cycle_id': 'cycle'}
    assert not complete(tmp_path, plan)
    path = tmp_path / 'queue.json'
    path.write_text(json.dumps({'submitted_plans': ['cycle'], 'queue': []}))
    assert complete(tmp_path, plan)
    path.write_text(json.dumps({'submitted_plans': ['cycle'], 'queue': [{}]}))
    assert not complete(tmp_path, plan)
    path.write_text(json.dumps({'submitted_plans': ['cycle'], 'judgments': {'a': {'status': 'paused'}}}))
    assert not complete(tmp_path, plan)


def test_no_duplicate_submission(tmp_path):
    task = {'id': 't', 'category': 'math', 'grader': 'exact', 'prompt': 'p'}
    queue = answer_queue(build_jobs([{'model': 'm', 'vendor': 'codex', 'effort': 'high'}], ['math']), [task])
    for item in queue:
        item['cycle_id'] = 'cycle'
    runner = Runner(tmp_path, gate=lambda *a, **k: {'decision': 'queued', 'reason': 'unavailable'})
    runner.tick(queue)
    runner.tick(queue)
    assert len(json.loads((tmp_path / 'queue.json').read_text())['queue']) == 3


def test_frozen_legacy_approval(tmp_path):
    import hashlib
    from auto_plan import eligible_tasks
    bank = tmp_path / 'bank'
    folder = bank / 't'
    folder.mkdir(parents=True)
    metadata = {'id': 't', 'category': 'math', 'job': 'deep-thinker', 'grader': 'exact'}
    (folder / 'task.json').write_text(json.dumps(metadata))
    (folder / 'prompt.md').write_text('approved')
    pins = {'t/' + p.name: hashlib.sha256(p.read_bytes()).hexdigest() for p in folder.iterdir()}
    (tmp_path / 'bank-freeze.json').write_text(json.dumps({'task_bank_sha256': 'hash', 'files': pins}))
    approval = {'approved': True, 'task_bank_sha256': 'hash', 'tasks': {'t': 'approved'}}
    assert eligible_tasks(tmp_path, bank, approval) == {'t'}
    (folder / 'prompt.md').write_text('changed')
    assert eligible_tasks(tmp_path, bank, approval) == set()


def test_plan_file_reuse_and_rollover(tmp_path):
    from auto_plan import ensure
    bank = tmp_path / 'bank'
    bank.mkdir()
    roster, known = tmp_path / 'roster.json', tmp_path / 'known.json'
    roster.write_text('{}')
    known.write_text('[]')
    state = tmp_path / 'state'
    path = ensure(state, roster, known, bank)
    first = json.loads(path.read_text())
    assert json.loads(ensure(state, roster, known, bank).read_text()) == first
    (state / 'queue.json').write_text(json.dumps({'queue': [], 'submitted_plans': [first['cycle_id']]}))
    assert json.loads(ensure(state, roster, known, bank).read_text())['cycle_id'] != first['cycle_id']


def test_google_neon_contender_only_when_cli_present(tmp_path, monkeypatch):
    agy = tmp_path / 'agy'
    monkeypatch.setenv('AGY_BINARY', str(agy))
    plan = generate(tmp_path, {}, [], [{'category': 'math'}])
    assert 'gemini-4-neon' not in [m['model'] for m in plan['models']]
    agy.write_text('')
    plan = generate(tmp_path, {}, [], [{'category': 'math'}])
    neon = [m for m in plan['models'] if m['model'] == 'gemini-4-neon']
    assert neon and neon[0]['vendor'] == 'google' and neon[0]['effort'] == 'xhigh'
    assert neon[0]['arrival'] and neon[0]['probe_efforts'] == ['high']
