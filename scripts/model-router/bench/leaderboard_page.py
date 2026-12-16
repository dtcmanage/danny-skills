"""Render saved M06 standings, M01 calls and M03 context without ranking again."""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
from html import escape
import json
from pathlib import Path
from typing import Any

from gauntlet import stale
from ranking import gauntlet_grades
from review import task_folders


def load_gauntlet(state: Path, tasks: Path | None = None) -> dict[str, Any]:
    """Read completed tick reports, using their write times as completion times."""
    tasks = tasks or Path(__file__).parent / 'tasks'
    categories = {}
    for folder, _ in task_folders(tasks).values():
        task = json.loads((folder / 'task.json').read_text())
        categories[task['id']] = task['category']
    stamps = {}
    latest = {}
    newest = -1
    grades = []
    for path in state.glob('runs/*/report.json'):
        try:
            report = json.loads(path.read_text())
        except (OSError, ValueError):
            continue  # A report still being written is skipped until the next render.
        grades.extend(gauntlet_grades(report))
        completed = path.stat().st_mtime
        if completed > newest:
            newest, latest = completed, report
        for call in report.get('calls', []):
            category = categories.get(call.get('task_id'))
            if category is not None:
                stamps[category] = max(stamps.get(category, completed), completed)
    return {'grades': grades, 'stale_standings': latest.get('stale_standings', []),
            'category_completed': {c: datetime.fromtimestamp(t, timezone.utc).isoformat()
                                   for c, t in stamps.items()}}


def render_page(ledger: list[dict[str, Any]], rankings: list[dict[str, Any]],
                community: dict[str, Any], output_path: Path, *,
                overall: dict[str, Any] | None = None,
                gauntlet: dict[str, Any] | None = None,
                now: datetime | None = None) -> Path:
    """Write exactly the requested file; all supplied text is escaped."""
    now = now or datetime.now(timezone.utc)
    def e(value: Any) -> str:
        return escape(str(value), quote=True)
    models = list(dict.fromkeys([r['model'] for c in rankings for r in c['models']]
                               + [r['model'] for r in (overall or {}).get('models', [])]))
    anchors = {m: f'model-{i}' for i, m in enumerate(models)}
    tabs = ['Overall', *(c['category'] for c in rankings), 'Speed', 'Token use', 'Class tag']
    sections = []
    for index, label in enumerate(tabs):
        if index == 0:
            rows = sorted((overall or {}).get('models', []), key=lambda r: -(r.get('score') or 0))
            content = '<p>' + e((overall or {}).get('label', 'Overall unavailable: no saved overall view')) + '</p>'
        elif index <= len(rankings):
            board = rankings[index - 1]
            rows = sorted(board['models'], key=lambda r: (r.get('quality_rank') is None,
                          r.get('quality_rank') or 0, -(r.get('default_score') or 0)))
            marks = []
            for key, title in [('first', '1st'), ('second', '2nd')]:
                pick = board.get(key)
                marks.append(title + ': ' + e(f"{pick['model']} ({pick.get('effort')})" if pick else 'unavailable'))
            stamp = ((gauntlet or {}).get('category_completed', {}).get(board['category'])
                     if gauntlet is not None else board.get('last_run') or board.get('generated_at'))
            age = 'unknown'
            if stamp:
                try:
                    dt = datetime.fromisoformat(stamp)
                    age = str(max(0, (now - (dt if dt.tzinfo else dt.replace(tzinfo=timezone.utc))).days)) + ' days'
                except (TypeError, ValueError):
                    stamp = None
            stale_models = (gauntlet or {}).get('stale_standings', [])
            is_stale = stale(stamp, now) or any(r['model'] in stale_models for r in rows)
            content = '<p>' + ' · '.join(marks) + ' · Data age: ' + e(age) + (' · STALE' if is_stale else '') + '</p>'
            if board.get('second_below_top_quality_rank'):
                content += '<p>2nd below top quality rank</p>'
        else:
            rows = [dict(r, category=c['category']) for c in rankings for r in c['models']]
            # Display saved values; these views do not derive new ranks.
            content = '<p>Saved category metrics</p>'
            metric = {'Speed': 'median_duration_ms', 'Token use': 'answer_tokens_per_passed'}.get(label)
            if metric:
                rows.sort(key=lambda r: (r.get(metric) is None, r.get(metric) or 0))
            if label == 'Class tag':
                tags = list(dict.fromkeys(str(r.get('class_tag', 'unknown')) for r in rows))
                content += '<label>Class tag <select id="class-filter"><option value="">All</option>' + ''.join('<option>' + e(t) + '</option>' for t in tags) + '</select></label>'
        content += '<p>Confidence: saved bootstrap quality intervals; overlapping intervals share ranks.</p>'
        content += '<table><thead><tr><th>Model</th><th>Effort</th><th>Rank</th><th>Quality</th><th>Speed (ms)</th><th>Tokens / pass</th><th>Class tag</th><th>Own pass rate</th><th>Quality interval</th><th>USD / pass</th><th>Coverage</th><th>Unknown reps</th><th>Pareto frontier</th><th>Dispatch failures</th><th>Retries</th></tr></thead><tbody>'
        for row in rows:
            content += '<tr data-class="' + e(row.get('class_tag', 'unknown')) + '"><td><a href="#' + anchors[row['model']] + '">' + e(row['model']) + '</a></td>'
            content += ''.join('<td>' + e(row.get(k, 'unknown')) + '</td>' for k in ('effort', 'quality_rank', 'quality', 'median_duration_ms', 'answer_tokens_per_passed', 'class_tag', 'own_quality', 'quality_interval', 'usd_per_passed', 'coverage', 'unknown', 'pareto', 'dispatch_failures', 'retries')) + '</tr>'
        sections.append(f'<section id="view-{index}" class="view"' + (' hidden' if index else '') + '><h2>' + e(label) + '</h2>' + content + '</tbody></table></section>')
    details = []
    for model in models:
        wins = [c['category'] + ' ' + title for c in rankings for key, title in [('first', '1st'), ('second', '2nd')] if c.get(key) and c[key]['model'] == model]
        calls = [r for r in ledger if r.get('model') == model]
        details.append('<article id="' + anchors[model] + '"><h2>' + e(model) + '</h2><p>Wins: ' + e(', '.join(wins) or 'None') + '</p><p>Ledger tasks: ' + e(', '.join(str(r.get('task_id', 'unknown')) for r in calls)) + '</p></article>')
    context = []
    for record in community.get('records', []):
        for source in record.get('sources', []):
            context.append('<p>' + e(record['model']) + ' · ' + e(record.get('category')) + ' · ' + e(source.get('raw_score')) + ' · ' + e(source.get('source')) + ' · ' + e(source.get('published_date')) + ' · ' + e(source.get('url')) + '</p>')
    html = '''<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Benchmark leaderboard</title><style>
body{font-family:"Myriad Pro",Arial,sans-serif;background:#fff;color:#202c3c;margin:2rem}nav{display:flex;flex-wrap:wrap;gap:.4rem}button{background:#f6f7f9;border:1px solid #dae0e7;border-radius:3px;padding:.6rem;color:#1d61a5;cursor:pointer}button[aria-selected=true]{background:#1d61a5;color:white}.layout{display:grid;grid-template-columns:3fr 1fr;gap:2rem}aside{background:#f6f7f9;padding:1rem;overflow-wrap:anywhere}table{border-collapse:collapse;width:100%}td,th{text-align:left;padding:.6rem;border-bottom:1px solid #dae0e7}article{border-top:1px solid #dae0e7;margin-top:2rem}@media(max-width:800px){.layout{display:block}table{display:block;overflow:auto}}
</style><h1>Benchmark leaderboard</h1><p>Shadow report · Dimension framework: provisional</p><nav role="tablist">'''
    html += ''.join(f'<button role="tab" aria-selected="{str(i == 0).lower()}" data-view="view-{i}">' + e(t) + '</button>' for i, t in enumerate(tabs))
    html += '</nav><div class="layout"><main>' + ''.join(sections + details) + '</main><aside><h2>Outside context</h2><p>Public benchmark scores · source and date</p>' + ''.join(context) + '</aside></div>'
    html += '''<script>document.querySelectorAll('[data-view]').forEach(b=>b.addEventListener('click',()=>{document.querySelectorAll('.view').forEach(s=>s.hidden=s.id!==b.dataset.view);document.querySelectorAll('[data-view]').forEach(t=>t.setAttribute('aria-selected',String(t===b)));}));document.querySelector('#class-filter').addEventListener('change',e=>{e.target.closest('section').querySelectorAll('tr[data-class]').forEach(r=>r.hidden=Boolean(e.target.value)&&r.dataset.class!==e.target.value);});</script></html>'''
    output_path.write_text(html, encoding='utf-8')
    return output_path


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('ledger', 'ranking', 'community', 'output'):
        parser.add_argument('--' + name, required=True, type=Path)
    parser.add_argument('--overall', type=Path)
    parser.add_argument('--gauntlet', type=Path, help='M05 gauntlet state folder (completed runs and stale standings)')
    args = parser.parse_args()
    ranking = json.loads(args.ranking.read_text())
    if isinstance(ranking, dict):
        ranking = [ranking]
    render_page([json.loads(line) for line in args.ledger.read_text().splitlines() if line.strip()],
                ranking, json.loads(args.community.read_text()), args.output,
                overall=json.loads(args.overall.read_text()) if args.overall else None,
                gauntlet=load_gauntlet(args.gauntlet) if args.gauntlet else None)


if __name__ == '__main__':
    main()
