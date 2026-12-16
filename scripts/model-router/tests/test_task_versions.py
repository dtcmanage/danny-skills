from __future__ import annotations

import json
from pathlib import Path
import subprocess
import sys

import pytest

BENCH = Path(__file__).resolve().parents[1] / 'bench'
sys.path.insert(0, str(BENCH))
import mine_tasks
import review
import task_versions as versions


ROSTER = json.loads(versions.DEFAULT_ROSTER.read_text())


def make_task(root: Path, name: str = 'fund-analysis', category: str = 'analysis',
              **extra: object) -> Path:
    folder = root / name
    folder.mkdir(parents=True)
    (folder / 'task.json').write_text(json.dumps({'category': category, 'job': 'deep-thinker',
                                                 'grader': 'exact', **extra}))
    (folder / 'prompt.md').write_text('Reconcile the synthetic fund report.')
    (folder / 'golden').mkdir()
    (folder / 'golden/answer.txt').write_text('Synthetic expected result')
    return folder


@pytest.mark.parametrize('relative', ['prompt.md', 'task.json', 'golden/answer.txt', 'fixtures/input.json', 'grader.py'])
def test_content_versions_and_index(tmp_path: Path, relative: str):
    tasks = tmp_path / 'tasks'
    first = make_task(tasks)
    second = make_task(tasks, 'letter', 'long-form-writing')
    before = versions.build_index(tasks)
    target = first / relative
    target.parent.mkdir(exist_ok=True)
    target.write_text(target.read_text() + ' ' if target.exists() else 'new fixture')
    after = versions.build_index(tasks)
    assert before['tasks'][first.name] != after['tasks'][first.name]
    assert before['tasks'][second.name] == after['tasks'][second.name]
    assert before['index_version'] != after['index_version']
    assert versions.changed_tasks(before, after) == [first.name]
    assert versions.tasks_to_rerun(before, after) == [first.name]
    with pytest.raises(ValueError, match='index versions'):
        versions.require_same_index(before, after)
    versions.require_same_index(after, after)


def test_paths_additions_retirements_and_caches(tmp_path: Path):
    tasks = tmp_path / 'tasks'
    first = make_task(tasks)
    before = versions.build_index(tasks)
    for ignored in review.IGNORED:
        folder = first / ignored
        folder.mkdir()
        (folder / 'junk').write_text('generated')
    assert versions.build_index(tasks) == before
    (first / 'prompt.md').rename(first / 'renamed.md')
    after = versions.build_index(tasks)
    assert after != before
    new = make_task(tasks, 'new-task')
    added = versions.build_index(tasks)
    assert versions.tasks_to_rerun(after, added) == [new.name]
    (first / 'task.json').unlink()
    retired = versions.build_index(tasks)
    assert versions.changed_tasks(added, retired) == [first.name]
    assert versions.tasks_to_rerun(added, retired) == []
    with pytest.raises(ValueError):
        versions.require_same_index({}, {})


def test_private_index_and_support_bytes(tmp_path: Path):
    tasks, private = tmp_path / 'tasks', tmp_path / 'private'
    make_task(tasks)
    task = make_task(private, 'private-task')
    before = versions.build_index(tasks, private)
    (task / 'prompt.md').write_text('edited')
    after = versions.build_index(tasks, private)
    assert versions.changed_tasks(before, after) == [task.name]
    (tasks / 'bank-support.txt').write_text('shared support')
    assert versions.build_index(tasks, private)['index_version'] != after['index_version']


def test_exact_version_approval_and_stale_forms(tmp_path: Path):
    tasks = tmp_path / 'tasks'
    task = make_task(tasks, source='session-log', status='candidate')
    page = review.Review(tasks, tmp_path / 'state/bench')
    pending = page.refresh()
    assert not versions.is_scoreable(task, pending)
    assert versions.scoreable_tasks(tasks, pending) == []
    assert page.choose(task.name, 'approved', pending['task_bank_sha256'])
    approved = page.refresh()
    assert versions.is_scoreable(task, approved)
    assert versions.scoreable_tasks(tasks, approved) == [task.name]
    sheet = page.artifact_path.parent / 'tasks' / task.name / f'{versions.task_version(task)}.html'
    assert sheet.is_file() and versions.task_version(task) in sheet.read_text()
    assert 'fieldset disabled' in sheet.read_text()
    (task / 'prompt.md').write_text('Changed task shape')
    assert not versions.is_scoreable(task, approved)
    assert versions.scoreable_tasks(tasks, approved) == []
    assert not page.choose(task.name, 'approved', pending['task_bank_sha256'])
    assert page.refresh()['tasks'][task.name] == 'pending'
    assert len(list(sheet.parent.glob('*.html'))) == 2
    value = page.refresh()
    assert page.choose(task.name, 'approved', value['task_bank_sha256'])
    assert versions.is_scoreable(task, page.refresh())
    assert not versions.is_scoreable(task, {'approved': True, 'tasks': {task.name: 'approved'}})


def test_drafts_never_score_even_with_forged_approval(tmp_path: Path):
    tasks = tmp_path / 'tasks'
    task = make_task(tasks, status='DRAFT', source='session-log')
    page = review.Review(tasks, tmp_path / 'state/bench')
    value = page.refresh()
    with pytest.raises(ValueError, match='DRAFT'):
        page.choose(task.name, 'approved', value['task_bank_sha256'])
    value['tasks'][task.name] = 'approved'
    assert not versions.is_scoreable(task, value)
    assert versions.scoreable_tasks(tasks, value) == []


def test_gaps_follow_roster_exclude_drafts_and_image(tmp_path: Path):
    tasks = tmp_path / 'tasks'
    make_task(tasks)
    make_task(tasks, 'draft', status='DRAFT')
    gaps = versions.category_gaps(tasks, ROSTER)
    assert set(gaps) == set(ROSTER['category_jobs']) - {'image-generation'}
    for category, row in gaps.items():
        assert row['target'] == (5 if category in versions.STRONG_COMMUNITY else 8)
        assert row['gap'] == row['target'] - (1 if category == 'analysis' else 0)
    assert gaps['analysis']['count'] == 1


@pytest.mark.parametrize('secret', [
    'sk-proj-abcdefghijklmno', 'ghp_abcdefghijklmnopqrstuvwxyz', 'Bearer abcdefghijklmnopqrstuvwxyz',
    'secret = hunter2', 'password: sensitive', 'api_key = sensitive',
    '"api_key": "short-secret"', 'token=short-secret', 'AWS_SECRET_ACCESS_KEY=short-secret',
    'private.person@example.org', '/home/person/Private Folder/report.csv',
    'C:\\Users\\person\\report.csv', '\\\\server\\private\\report.csv',
    'https://example.org/?sig=secretvalue', 'eyJabc.defghijklmnop.abcdefghijkl',
    '-----BEGIN PRIVATE KEY-----\nsensitive\n-----END PRIVATE KEY-----',
    'U1234567', 'src/private/report.csv',
])
def test_scrubber_removes_source_details(secret: str):
    clean = mine_tasks.scrub('Analyze the synthetic fund report\n' + secret)
    assert secret not in clean
    assert 'Analyze the synthetic fund report' in clean


def test_mining_claude_codex_caps_and_no_execution(tmp_path: Path):
    source = tmp_path / 'synthetic'
    source.mkdir()
    rows = []
    for category in ROSTER['category_jobs']:
        for i in range(4):
            text = f'Analyze Danny recurring work shape {category} variant {i}. Contact person@example.org\npassword=synthetic-secret'
            rows.append({'type': 'user', 'category': category,
                         'message': {'role': 'user', 'content': [{'type': 'text', 'text': text}]}})
    rows.append({'type': 'assistant', 'message': {'role': 'assistant', 'content': 'Do not mine assistant-only-marker'}})
    (source / 'claude.jsonl').write_text('\n'.join(json.dumps(row) for row in rows))
    (source / 'codex.jsonl').write_text(json.dumps({'type': 'response_item', 'payload': {
        'role': 'user', 'content': [{'type': 'input_text', 'text': 'Fix Python endpoint in the recurring build flow'}]}}))
    output = tmp_path / 'drafts'
    # Use a roster with a single category for a clear cap/deduplication assertion.
    drafts = mine_tasks.mine_tasks(source, output, {'category_jobs': {'analysis': 'deep-thinker'}})
    assert len(drafts) == 2
    all_text = '\n'.join(p.read_text() for p in output.rglob('*') if p.is_file())
    assert 'person@example.org' not in all_text and 'synthetic-secret' not in all_text
    assert str(source) not in all_text and 'assistant-only-marker' not in all_text
    for task in drafts:
        meta = json.loads((task / 'task.json').read_text())
        assert meta['status'] == 'DRAFT' and meta['source'] == 'session-log'
        assert not versions.is_scoreable(task, {})
    # A new pass can propose the next two shapes, without modifying older drafts.
    old = {p: p.read_bytes() for p in output.rglob('*') if p.is_file()}
    assert len(mine_tasks.mine_tasks(source, output, {'category_jobs': {'analysis': 'deep-thinker'}})) == 2
    assert all(p.read_bytes() == data for p, data in old.items())
    with pytest.raises(ValueError, match='separate'):
        mine_tasks.mine_tasks(source, source / 'output', ROSTER)


@pytest.mark.parametrize('record', [
    {'type': 'response_item', 'payload': {'role': 'user', 'content': [{'type': 'input_text', 'text': 'Plan the build roadmap'}]}},
    {'type': 'event_msg', 'payload': {'type': 'user_message', 'message': 'Plan the build roadmap'}},
    {'type': 'user', 'message': {'role': 'user', 'content': 'Plan the build roadmap'}},
])
def test_transcript_formats_and_cli(tmp_path: Path, record: dict):
    source = tmp_path / 'synthetic.jsonl'
    source.write_text(json.dumps(record) + '\ninvalid json line\n')
    output = tmp_path / 'drafts'
    result = subprocess.run([sys.executable, str(BENCH / 'mine_tasks.py'), '--source', str(source),
                             '--output', str(output)], capture_output=True, text=True, timeout=15)
    assert result.returncode == 0, result.stderr
    assert json.loads(result.stdout)['drafts_created'] == 1
    task = next(output.iterdir())
    assert json.loads((task / 'task.json').read_text())['category'] == 'planning'


def test_index_cli_reports_changes_and_gaps(tmp_path: Path):
    tasks = tmp_path / 'tasks'
    task = make_task(tasks)
    previous = tmp_path / 'previous.json'
    previous.write_text(json.dumps(versions.build_index(tasks)))
    (task / 'prompt.md').write_text('Changed synthetic prompt')
    result = subprocess.run([sys.executable, str(BENCH / 'task_versions.py'), '--tasks', str(tasks),
                             '--previous', str(previous)], capture_output=True, text=True, timeout=15)
    assert result.returncode == 0, result.stderr
    value = json.loads(result.stdout)
    assert value['tasks_to_rerun'] == [task.name]
    assert value['category_gaps']['analysis']['gap'] == 7


def test_excluded_categories_and_full_roster_cap(tmp_path: Path):
    source = tmp_path / 'synthetic.json'
    source.write_text(json.dumps([
        {'type': 'user', 'category': category, 'message': {'role': 'user',
         'content': f'Analyze recurring {category} request {number}'}}
        for category in ROSTER['category_jobs'] for number in range(4)]))
    drafts = mine_tasks.mine_tasks(source, tmp_path / 'drafts', ROSTER)
    counts = dict.fromkeys(set(ROSTER['category_jobs']) - {'image-generation'}, 0)
    for folder in drafts:
        counts[json.loads((folder / 'task.json').read_text())['category']] += 1
    assert set(counts.values()) == {2}
    assert len(drafts) == 2 * len(counts)


def test_mined_promotion_requires_golden_before_exact_approval(tmp_path: Path):
    tasks = tmp_path / 'tasks'
    task = make_task(tasks, status='candidate', source='session-log')
    (task / 'golden/answer.txt').unlink()
    page = review.Review(tasks, tmp_path / 'state/bench')
    value = page.refresh()
    with pytest.raises(ValueError, match='golden'):
        page.choose(task.name, 'approved', value['task_bank_sha256'])
    value['tasks'][task.name] = 'approved'
    assert not versions.is_scoreable(task, value)
    (task / 'golden/answer.txt').write_text('Synthetic expected result')
    assert not versions.is_scoreable(task, value)
    current = page.refresh()
    assert page.choose(task.name, 'approved', current['task_bank_sha256'])
    assert versions.is_scoreable(task, page.refresh())


def test_mining_configured_fake_names(tmp_path, monkeypatch):
    from mine_tasks import scrub
    names = tmp_path / 'names.txt'
    names.write_text('Zelda Example\nImaginary Partners LP\nFictional Counterparty\n')
    monkeypatch.setenv('BENCH_REDACT_NAMES_FILE', str(names))
    assert scrub('Ask zelda example and Imaginary Partners LP about Fictional Counterparty') == 'Ask [REDACTED-NAME] and [REDACTED-NAME] about [REDACTED-NAME]'
    assert scrub('Implement Python Type Hints') == 'Implement Python Type Hints'
