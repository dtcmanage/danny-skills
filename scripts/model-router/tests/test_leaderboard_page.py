import sys
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bench'))
from leaderboard_page import render_page


def load_gauntlet(*args):
    from leaderboard_page import load_gauntlet as load
    return load(*args)
from gauntlet import build_jobs, answer_queue


def completed_state(tmp_path, category, days=1):
    import json
    import os
    import gauntlet as g
    task = dict(id=category, version=1, category=category, prompt='fixture',
                grader='exact', path='/synthetic')
    bank = tmp_path / ('bank-' + category)
    folder = bank / category
    folder.mkdir(parents=True)
    (folder / 'task.json').write_text(json.dumps(task))
    state = tmp_path / ('state-' + category)
    jobs = g.build_jobs([dict(model='fixture', vendor='codex', effort='low')], [category])
    report = g.Runner(state,
        dispatch=lambda r: dict(status='ok', answer='fixture', usage=dict(input=1, output=1)),
        gate=lambda v, **kw: dict(decision='continue' if kw['running'] else 'start',
                                  reason='within_window')).tick(g.answer_queue(jobs, [task]))
    assert report['queued'] == 0 and report['calls']
    stamp = datetime(2026, 12, 16-days, tzinfo=timezone.utc).timestamp()
    for path in state.glob('runs/*/report.json'):
        os.utime(path, (stamp, stamp))
    return state, bank


def test_ledger_age_and_crash_inputs(tmp_path):
    board = dict(category='writing', first=None, second=None, last_run='invalid',
                 models=[dict(model='category-only')])
    target = tmp_path / 'board.html'
    now = datetime(2026, 12, 16, tzinfo=timezone.utc)
    render_page([], [board], {}, target, now=now,
                overall=dict(models=[dict(model='overall-only')]))
    assert 'href="#model-1"' in target.read_text()
    assert 'Data age: unknown' in target.read_text()
    render_page([], [board], {}, target, now=now, gauntlet=load_gauntlet(*completed_state(tmp_path, 'writing')))
    assert 'Data age: 1 days' in target.read_text()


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


def test_structured_views_and_ledger_age(tmp_path):
    from bs4 import BeautifulSoup
    a = dict(model='a', quality_rank=2, median_duration_ms=1,
             answer_tokens_per_passed=30, class_tag='open')
    b = dict(model='b', quality_rank=1, median_duration_ms=9,
             answer_tokens_per_passed=2, class_tag='closed')
    board = dict(category='coding', first=dict(model='b', effort='high'),
                 second=dict(model='a', effort='low'), models=[a, b])
    target = tmp_path / 'page.html'
    render_page([],
                [board], {}, target, gauntlet=load_gauntlet(*completed_state(tmp_path, 'coding')), overall=dict(models=[dict(a, score=10), dict(b, score=1)]),
                now=datetime(2026, 12, 16, tzinfo=timezone.utc))
    soup = BeautifulSoup(target.read_text(), 'html.parser')
    assert [t.text for t in soup.select('[role=tab]')] == ['Overall', 'coding', 'Speed', 'Token use', 'Class tag']
    views = soup.select('section.view')
    assert [[r.select_one('td a').text for r in v.select('tbody tr')] for v in views] == [
        ['a', 'b'], ['b', 'a'], ['a', 'b'], ['b', 'a'], ['a', 'b']]
    assert [o.text for o in soup.select('#class-filter option')] == ['All', 'open', 'closed']
    assert [r['data-class'] for r in views[-1].select('tbody tr')] == ['open', 'closed']
    assert 'Data age: 1 days' in views[1].text
    assert [a.select('p')[0].text for a in soup.select('article')] == ['Wins: coding 2nd', 'Wins: coding 1st']


def test_every_rendered_field_escaped(tmp_path):
    from bs4 import BeautifulSoup
    hostile = '<img src=x onerror="alert(1)">&\''
    row = {key: hostile for key in ('model', 'effort', 'quality', 'class_tag',
        'own_quality', 'quality_interval', 'usd_per_passed', 'coverage', 'unknown',
        'pareto', 'dispatch_failures', 'retries')}
    row.update(quality_rank=hostile, median_duration_ms=hostile, answer_tokens_per_passed=hostile)
    board = dict(category=hostile, first=dict(model=hostile, effort=hostile),
                 second=dict(model=hostile, effort=hostile), models=[row])
    target = tmp_path / 'escaped.html'
    render_page([dict(model=hostile, task_id=hostile)], [board],
        dict(records=[dict(model=hostile, category=hostile, sources=[dict(
            source=hostile, raw_score=hostile, published_date=hostile, url=hostile)])]),
        target, overall=dict(label=hostile, models=[dict(row, score=1)]))
    soup = BeautifulSoup(target.read_text(), 'html.parser')
    assert not soup.select('img')
    assert len(soup.select('script')) == 1
    assert all(cell.text == hostile for cell in soup.select('section')[1].select('td'))
    assert soup.select_one('aside p:last-child').text.count(hostile) == 6
    assert hostile in soup.select_one('article').text


def test_class_filter_executes(tmp_path):
    import subprocess
    from bs4 import BeautifulSoup
    target = tmp_path / 'filter.html'
    render_page([], [dict(category='coding', first=None, second=None, models=[
        dict(model='a', class_tag='open'), dict(model='b', class_tag='closed')])], {}, target)
    script = BeautifulSoup(target.read_text(), 'html.parser').script.text
    harness = """
const rows=[{dataset:{class:'open'},hidden:false},{dataset:{class:'closed'},hidden:false}];
let handler;
const select={addEventListener:(event,fn)=>handler=fn};
global.document={querySelectorAll:()=>[],querySelector:()=>select};
""" + script + """
for(const [value,expected] of [['open',[false,true]],['closed',[true,false]],['',[false,false]]]) {
 handler({target:{value,closest:()=>({querySelectorAll:()=>rows})}});
 if(JSON.stringify(rows.map(r=>r.hidden))!==JSON.stringify(expected)) process.exit(1);
}
"""
    subprocess.run(['node', '-e', harness], check=True, timeout=10)

def test_completed_categories_and_missing_runs(tmp_path, monkeypatch):
    import json
    import os
    from bs4 import BeautifulSoup
    state, bank = completed_state(tmp_path, 'writing', 2)
    other, other_bank = completed_state(tmp_path, 'coding', 1)
    import shutil
    shutil.copytree(other_bank / 'coding', bank / 'coding')
    shutil.copytree(next(other.glob('runs/*')), state / 'runs' / 'newest')
    newest = state / 'runs/newest/report.json'
    report = json.loads(newest.read_text())
    report['stale_standings'] = ['fixture']
    newest.write_text(json.dumps(report))
    stamp = datetime(2026, 12, 15, tzinfo=timezone.utc).timestamp()
    os.utime(newest, (stamp, stamp))
    boards = [dict(category=c, first=None, second=None, models=[dict(model='fixture')])
              for c in ('writing', 'coding', 'unknown')]
    target = tmp_path / 'ages.html'
    render_page([], boards, {}, target, gauntlet=load_gauntlet(state, bank),
                now=datetime(2026, 12, 16, tzinfo=timezone.utc))
    sections = BeautifulSoup(target.read_text(), 'html.parser').select('section')[1:4]
    assert all(text in section.text for text, section in
               zip(['Data age: 2 days', 'Data age: 1 days', 'Data age: unknown'], sections))
    assert all('STALE' in section.text for section in sections)
    assert load_gauntlet(tmp_path / 'missing', bank)['category_completed'] == {}
    # Unknown task IDs never fabricate category freshness.
    assert load_gauntlet(state, other_bank)['category_completed'].keys() == {'coding'}

    # Exercise the CLI with the same completed producer state and task-bank helper.
    import leaderboard_page as page
    from review import task_folders
    monkeypatch.setattr(page, 'task_folders', lambda _: task_folders(bank))
    for name, data in [('ledger', ''), ('ranking', json.dumps(boards)), ('community', '{}')]:
        (tmp_path / name).write_text(data)
    monkeypatch.setattr(sys, 'argv', ['leaderboard_page', '--ledger', str(tmp_path / 'ledger'),
        '--ranking', str(tmp_path / 'ranking'), '--community', str(tmp_path / 'community'),
        '--output', str(target), '--gauntlet', str(state)])
    monkeypatch.setattr(page, 'datetime', type('Clock', (), {
        'now': staticmethod(lambda tz: datetime(2026, 12, 16, tzinfo=tz)),
        'fromtimestamp': staticmethod(datetime.fromtimestamp),
        'fromisoformat': staticmethod(datetime.fromisoformat)}))
    page.main()
    sections = BeautifulSoup(target.read_text(), 'html.parser').select('section')[1:4]
    assert 'Data age: 2 days' in sections[0].text
    assert 'Data age: 1 days' in sections[1].text
    assert all('STALE' in section.text for section in sections)


def test_partly_written_report_is_skipped(tmp_path):
    state, bank = completed_state(tmp_path, 'writing')
    broken = state / 'runs' / 'zz-partial'
    broken.mkdir(parents=True)
    (broken / 'report.json').write_text('{"calls": [')
    result = load_gauntlet(state, bank)
    assert 'writing' in result['category_completed']
