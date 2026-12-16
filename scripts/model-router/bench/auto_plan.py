"""Build durable gauntlet cycles from published contenders and approved tasks."""
from __future__ import annotations
import argparse
import json
from pathlib import Path
import sys
from uuid import uuid4
from task_versions import scoreable_tasks
from review import task_folders
from community_scores import pre_screen

REQUIRED = ('gpt-6.3-astra', 'gpt-6.1-sol', 'gpt-6.2-sol', 'gpt-6.3-sol',
            'claude-opus-5-5', 'claude-fable-5-2', 'gemini-4-neon')
DEFAULTS = {'claude': 'high', 'codex': 'medium', 'google': 'xhigh'}
EFFORTS = {'claude': ['low', 'medium', 'high', 'max'],
           'codex': ['low', 'medium', 'high', 'xhigh'], 'google': ['low', 'medium', 'high', 'xhigh']}

# known-models discovery polls only OpenAI and Anthropic; the bench reaches Google
# solely through google_transport's Neon CLI, so its contenders are listed here.
GOOGLE_CONTENDERS = ('gemini-4-neon',)


def google_available():
    import os
    return Path(os.environ.get('AGY_BINARY', str(Path.home() / '.local/share/gemini-neon-eval/bin/agy'))).expanduser().exists()


def read(path, default):
    return json.loads(path.read_text()) if path.exists() else default


def complete(state, plan):
    data = read(state / 'queue.json', {})
    if data.get('queue') or any(g.get('status') != 'complete' for g in data.get('judgments', {}).values()):
        return False
    return plan.get('cycle_id') in data.get('submitted_plans', [])


def generate(state, roster, known, tasks):
    models = {}
    incumbents = {}
    for category, job in roster.get('category_jobs', {}).items():
        slot = roster.get('categories', {}).get(category, roster.get('jobs', {}).get(job, {}))
        incumbents[category] = slot.get('first')
    for slot in [*roster.get('jobs', {}).values(), *roster.get('categories', {}).values()]:
        for role in ('first', 'backup'):
            vendor, model = slot.get(role + '_vendor'), slot.get(role)
            if vendor in DEFAULTS and model and slot.get(role + '_effort') is not None:
                models.setdefault(model, dict(model=model, vendor=vendor, effort=slot.get(role + '_effort', DEFAULTS[vendor])))
    for row in known:
        vendor = row.get('lane', row.get('vendor'))
        vendor = {'anthropic': 'claude', 'openai': 'codex'}.get(vendor, vendor)
        if vendor in DEFAULTS and row.get('status') != 'missing':
            model = row.get('id', row.get('model'))
            if model:
                models.setdefault(model, dict(model=model, vendor=vendor, effort=DEFAULTS[vendor]))
    if google_available():
        for model in GOOGLE_CONTENDERS:
            models.setdefault(model, dict(model=model, vendor='google', effort=DEFAULTS['google']))
    history = {}
    ledger = state / 'ledger.jsonl'
    if ledger.exists():
        for line in ledger.read_text().splitlines():
            row = json.loads(line)
            for role in ('candidate', 'incumbent'):
                model = row.get(role, {}).get('model')
                if model:
                    history[model] = max(history.get(model, ''), row.get('at_utc', ''))
    for path in state.glob('runs/*/report.json'):
        report = read(path, {})
        for row in report.get('calls', []):
            if row.get('purpose', row.get('role')) == 'answer':
                model = row['model']
                from datetime import datetime, timezone
                stamp = report.get('at_utc') or datetime.fromtimestamp(path.stat().st_mtime, timezone.utc).isoformat()
                history[model] = max(history.get(model, ''), stamp)
    categories = sorted({t['category'] for t in tasks if t['category'] != 'image-generation'})
    community = read(state / 'community-scores.json', {}).get('records', [])
    for model in models.values():
        name, effort = model['model'], model['effort']
        model['last_run'] = history.get(name)
        model['arrival'] = name not in history
        levels = EFFORTS[model['vendor']]
        model['probe_efforts'] = ([levels[i] for i in range(len(levels)) if effort in levels and abs(i-levels.index(effort)) == 1]
                                  if model['arrival'] else [])
        model['categories'] = []
        for category in categories:
            records = [r for r in community if r['model'] == name and r['category'] == category and r.get('effort') in (None, effort)]
            sources = [s for r in records for s in r.get('sources', [])]
            if all(pre_screen(s.get('raw_score'), s.get('public_leader_score'), incumbent=incumbents.get(category) == name) for s in sources):
                model['categories'].append(category)
    diagnostics = [f'{name}: absent from published roster and eligible known-models' for name in REQUIRED if name not in models]
    return dict(cycle_id=uuid4().hex, models=sorted(models.values(), key=lambda m: (m['last_run'] is not None, m['last_run'] or '', m['model'])),
                categories=categories, tasks=tasks, diagnostics=diagnostics)


def eligible_tasks(state, bank, approval, private=None):
    allowed = set(scoreable_tasks(bank, approval, private))
    # Legacy golden reviews pin the entire frozen bank rather than index_version.
    freeze = read(state / 'bank-freeze.json', {})
    if (approval.get('approved') is True and freeze.get('task_bank_sha256')
            and approval.get('task_bank_sha256') == freeze['task_bank_sha256']):
        import hashlib
        for name, (folder, _) in task_folders(bank, private).items():
            prefix = ('private/' if private and folder.is_relative_to(private) else '') + name + '/'
            pins = {key[len(prefix):]: value for key, value in freeze.get('files', {}).items() if key.startswith(prefix)}
            if (approval.get('tasks', {}).get(name) == 'approved' and pins
                    and all((folder / key).is_file() and hashlib.sha256((folder / key).read_bytes()).hexdigest() == value for key, value in pins.items())):
                allowed.add(name)
    return allowed


def ensure(state, roster, known, bank, private=None):
    path = state / 'plan.json'
    plan = read(path, {})
    if plan and not complete(state, plan):
        return path
    approval = read(state / 'golden-approval.json', {})
    allowed = eligible_tasks(state, bank, approval, private)
    tasks = []
    for name, (folder, _) in task_folders(bank, private).items():
        if name not in allowed:
            continue
        task = read(folder / 'task.json', {})
        if task['category'] == 'image-generation':
            continue
        task.update(path=str(folder.resolve()), prompt=(folder / 'prompt.md').read_text())
        if (folder / 'golden/rubric.json').exists():
            task['rubric'] = read(folder / 'golden/rubric.json', {})
        tasks.append(task)
    plan = generate(state, read(roster, {}), read(known, []), tasks)
    state.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix('.tmp')
    temporary.write_text(json.dumps(plan, indent=2) + '\n')
    temporary.replace(path)
    for message in plan['diagnostics']:
        print(message, file=sys.stderr)
    return path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('state', 'roster', 'known'):
        parser.add_argument('--' + name, required=True, type=Path)
    parser.add_argument('--bank', type=Path, default=Path(__file__).with_name('tasks'))
    args = parser.parse_args()
    print(ensure(args.state, args.roster, args.known, args.bank, args.known.parent.parent / 'bench-private-bank'))

if __name__ == '__main__':
    main()
