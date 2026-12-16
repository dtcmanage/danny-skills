"""Local-only community import and pre-screen contracts."""
import csv
import json
from pathlib import Path
import subprocess
import sys

import pytest

BENCH = Path(__file__).resolve().parents[1] / 'bench'
sys.path.insert(0, str(BENCH))
import community_scores as community
from review import TASKS, task_folders


def row(model='a', score=80, effort=None, published='2026-12-01', **kwargs):
    return dict(model=model, score=score, effort=effort, source='Example', metric='accuracy',
                published_date=published, **kwargs)


@pytest.fixture
def source_map(tmp_path):
    path = tmp_path / 'sources.json'
    path.write_text(json.dumps(dict(dimension_framework='provisional', categories={
        'math': [dict(name='Example', url='https://example.org/', metric='accuracy')]})))
    return path


def run_import(tmp_path, source_map, rows, contenders, suffix='.json'):
    path = tmp_path / ('input' + suffix)
    if suffix == '.csv':
        with path.open('w', newline='') as stream:
            writer = csv.DictWriter(stream, fieldnames=list(row()))
            writer.writeheader()
            writer.writerows(rows)
    else:
        path.write_text(json.dumps(rows))
    output = tmp_path / 'state' / 'scores.json'
    result = community.import_scores(path, contenders, output_path=output, sources_path=source_map)
    assert json.loads(output.read_text()) == result
    assert result['output_path'] == str(output)
    assert result['dimension_framework'] == 'provisional'
    return result['records']


@pytest.mark.parametrize('suffix', ['.csv', '.json'])
def test_normalization_and_public_leader(tmp_path, source_map, suffix):
    records = run_import(tmp_path, source_map,
        [row('a', 40), row('b', 60), row('c', 80), row('outside', 100)],
        [dict(model=m) for m in 'abc'], suffix)
    assert [r['community_score'] for r in records] == [0, .5, 1]
    assert [r['sources'][0]['raw_score'] for r in records] == [40, 60, 80]
    assert records[0]['sources'][0] == dict(source='Example', url='https://example.org/',
        metric='accuracy', raw_score=40, normalized_score=0, published_date='2026-12-01',
        matched_effort=None, public_leader_score=100)


@pytest.mark.parametrize('scores', [[50], [50, 50]])
def test_zero_range(tmp_path, source_map, scores):
    records = run_import(tmp_path, source_map, [row(str(i), s) for i, s in enumerate(scores)],
                         [dict(model=str(i)) for i in range(len(scores))])
    assert [r['community_score'] for r in records] == [1] * len(scores)


def test_model_effort_matching_and_latest(tmp_path, source_map):
    records = run_import(tmp_path, source_map,
        [row('a', 90, 'high', '2026-11-01'), row('a', 70, 'high'),
         row('a', 10, 'low'), row('b', 60)],
        [dict(model='a', effort='high'), dict(model='a', effort='medium'),
         dict(model='b', effort='high'), dict(model='A', effort='high')])
    assert [r['community_score'] for r in records] == [1, None, 0, None]
    assert records[0]['sources'][0]['raw_score'] == 70
    assert records[0]['sources'][0]['matched_effort'] == 'high'
    assert records[2]['sources'][0]['matched_effort'] is None
    assert records[1]['own_only'] and records[1]['sources'] == []
    assert records[0]['sources'][0]['public_leader_score'] == 70


def test_same_date_effort_specific_result_wins(tmp_path, source_map):
    records = run_import(tmp_path, source_map, [row(score=90), row(score=75, effort='high')],
                         [dict(model='a', effort='high')])
    assert records[0]['sources'][0]['raw_score'] == 75


def test_absent_scores_and_wrong_metric_are_own_only(tmp_path, source_map):
    wrong_metric = row()
    wrong_metric['metric'] = 'other'
    records = run_import(tmp_path, source_map, [row(score=None), wrong_metric], [dict(model='a')])
    assert records[0]['community_score'] is None
    assert records[0]['own_only']


def test_multiple_sources_are_normalized_separately(tmp_path, source_map):
    data = json.loads(source_map.read_text())
    data['categories']['math'].append(dict(name='Second', url='https://example.org/2', metric='accuracy'))
    source_map.write_text(json.dumps(data))
    second_a, second_b = row('a', 100), row('b', 0)
    second_a['source'] = second_b['source'] = 'Second'
    records = run_import(tmp_path, source_map, [row('a', 10), row('b', 30), second_a, second_b],
                         [dict(model='a'), dict(model='b')])
    assert [r['community_score'] for r in records] == [.5, .5]


@pytest.mark.parametrize('score,leader,incumbent,expected', [
    (85, 100, False, True), (84.99, 100, False, False), (0, 100, True, True),
    (None, 100, False, True), (10, None, False, True), (95, 90, False, True)])
def test_pre_screen(score, leader, incumbent, expected):
    assert community.pre_screen(score, leader, incumbent=incumbent) is expected


@pytest.mark.parametrize('score', [-1, 101, float('nan'), float('inf'), True, 'bad'])
def test_invalid_scores_fail_before_output(tmp_path, source_map, score):
    with pytest.raises(ValueError):
        run_import(tmp_path, source_map, [row(score=score)], [dict(model='a')])
    assert not (tmp_path / 'state/scores.json').exists()


def test_conflicting_latest_scores_fail(tmp_path, source_map):
    with pytest.raises(ValueError, match='Conflicting'):
        run_import(tmp_path, source_map, [row(score=70), row(score=80)], [dict(model='a')])


def test_source_map_covers_existing_bank():
    categories = {json.loads((path / 'task.json').read_text())['category']
                  for path, _ in task_folders(TASKS).values()}
    data = json.loads(community.DEFAULT_SOURCES.read_text())
    assert categories - {'image-generation'} == set(data['categories'])
    assert 'image-generation' not in data['categories']
    for sources in data['categories'].values():
        assert sources
        assert all(s['name'] and s['url'].startswith('https://') and s['metric'] for s in sources)
    assert '.cache' in community.DEFAULT_OUTPUT.parts


def test_cli_writes_explicit_output(tmp_path, source_map):
    export, contenders, output = [tmp_path / name for name in ('export.json', 'contenders.json', 'out.json')]
    export.write_text(json.dumps([row()]))
    contenders.write_text(json.dumps([dict(model='a')]))
    process = subprocess.run([sys.executable, str(BENCH / 'community_scores.py'),
        '--input', str(export), '--contenders', str(contenders), '--sources', str(source_map),
        '--output', str(output)], capture_output=True, text=True, timeout=15)
    assert process.returncode == 0, process.stderr
    assert json.loads(output.read_text())['records'][0]['community_score'] == 1


def test_cli_requires_output(tmp_path):
    process = subprocess.run([sys.executable, str(BENCH / 'community_scores.py'),
                              '--input', str(tmp_path / 'unused'), '--contenders', str(tmp_path / 'unused')],
                             capture_output=True, text=True, timeout=15)
    assert process.returncode == 2
    assert '--output' in process.stderr
