import sys
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bench'))
from leaderboard_page import render_page


def test_render(tmp_path):
    hostile = '<script>alert("x")</script>'
    board = dict(category='coding', first=dict(model=hostile, effort='high'),
                 second=dict(model='backup', effort='low'), last_run='2026-01-01T00:00:00+00:00',
                 models=[dict(model=hostile, quality_rank=1, quality=.9, class_tag='open')])
    target = tmp_path / 'board.html'
    render_page([dict(model=hostile, task_id=hostile)], [board],
                dict(records=[dict(model=hostile, category='coding', sources=[dict(
                    source=hostile, raw_score=90, published_date='2026-12-01')])]), target,
                now=datetime(2026, 12, 16, tzinfo=timezone.utc))
    html = target.read_text()
    for text in ['Overall', 'coding', 'Speed', 'Token use', 'Class tag', '1st:', '2nd:',
                 'Data age:', 'STALE', 'Wins:', 'Outside context', '2026-12-01',
                 'source and date', 'id="model-0"', '&lt;script&gt;']:
        assert text in html
    assert hostile not in html
    assert list(tmp_path.iterdir()) == [target]


def test_gauntlet_staleness_and_saved_overall(tmp_path):
    board = dict(category='writing', first=dict(model='model', effort='medium'), second=None,
                 last_run='2026-12-15T00:00:00+00:00', models=[dict(model='model')])
    target = tmp_path / 'board.html'
    now = datetime(2026, 12, 16, tzinfo=timezone.utc)
    render_page([], [board], {}, target, now=now,
                overall=dict(label='Equal weight per shared category', models=[dict(model='model')]))
    assert 'STALE' not in target.read_text()
    assert 'Data age: 1 days' in target.read_text()
    assert 'Equal weight per shared category' in target.read_text()
    render_page([], [board], {}, target, now=now, gauntlet=dict(stale_standings=['model']))
    assert 'STALE' in target.read_text()
