"""Durable spare-window gauntlet queue. State is explicit; no implicit live run."""
from __future__ import annotations

import argparse
import fcntl
from concurrent.futures import ThreadPoolExecutor, wait, FIRST_COMPLETED
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
import subprocess
import tempfile
import time
from uuid import uuid4

from bench_engine import grade_answer
from bench_ledger import append_per_call, per_call_record
from google_transport import call as google_call
from judge_panel import JudgePanel
from spare_window import decide

VENDORS = ('claude', 'codex', 'google')


def stale(last_run, now):
    """Missing or six-week-old standings need a freshness marker."""
    return not last_run or now - datetime.fromisoformat(last_run) >= timedelta(weeks=6)


def build_jobs(models, categories):
    """Each category uses one main effort; arrivals get separate small probes."""
    jobs = []
    for model in models:
        for category in categories:
            for effort in [model['effort']] + (model.get('probe_efforts', []) if model.get('arrival') else []):
                jobs.append({**model, 'category': category, 'effort': effort,
                             'probe': effort != model['effort']})
    return sorted(jobs, key=lambda j: (not j.get('arrival', False), j.get('last_run') or '',
                                      j['model'], j['category'], j['probe']))


def answer_queue(jobs, tasks):
    queue = []
    for job in jobs:
        selected = [t for t in tasks if t['category'] == job['category']]
        if job['probe']:
            selected = selected[:1]
        for task in selected:
            for rep in range(1, 4):
                queue.append({'model': job['model'], 'vendor': job['vendor'], 'effort': job['effort'],
                              'purpose': 'answer', 'prompt': task['prompt'], 'task': task,
                              'rep': rep, 'attempt': 1, 'probe': job['probe'],
                              'arrival': job.get('arrival', False), 'last_run': job.get('last_run') or '',
                              'stale': stale(job.get('last_run'), datetime.now(timezone.utc)),
                              'answer_id': uuid4().hex})
    return queue


def transport(request):
    """Reuse the existing isolated CLI dispatch without comparison side effects."""
    if request['vendor'] == 'google':
        return google_call(request)
    entry = Path(__file__).with_name('run-gauntlet.ps1')
    result = subprocess.run(['pwsh', '-NoProfile', '-File', str(entry), '-Dispatch'],
                            input=json.dumps(request), text=True, capture_output=True,
                            timeout=360)
    if result.returncode:
        return {'status': 'unknown', 'failure_category': 'cli_error'}
    return json.loads(result.stdout)


class Runner:
    """One process owns the queue; up to two answer/judge calls per vendor."""

    def __init__(self, state, *, dispatch=transport, gate=decide,
                 clock=lambda: datetime.now(timezone.utc), prices=None):
        self.state = Path(state)
        self.dispatch, self.gate, self.clock = dispatch, gate, clock
        self.prices = prices or {}
        self.panel = JudgePanel(dispatch)

    def tick(self, queue=None):
        self.state.mkdir(parents=True, exist_ok=True)
        saved = self.state / 'queue.json'
        data = json.loads(saved.read_text()) if saved.exists() else {'queue': [], 'stale_since': {}, 'judgments': {}}
        if queue is not None:
            data['queue'].extend(queue)
            data['queue'].sort(key=lambda i: (i['purpose'] != 'judge',
                                              not i.get('arrival', False), i.get('last_run', '')))
        pending = data['queue']
        stale_models = sorted({i['model'] for i in pending if i.get('stale')})
        run = self.state / 'runs' / uuid4().hex
        run.mkdir(parents=True)
        active = {v: 0 for v in VENDORS}
        running = {v: False for v in VENDORS}
        records, outcomes, alerts = [], [], []

        def check(vendor):
            now = self.clock()
            reading = self.gate(vendor, running=running[vendor], now=now)
            if reading['reason'] == 'stale_reading':
                since = data['stale_since'].setdefault(vendor, now.isoformat())
                if now - datetime.fromisoformat(since) >= timedelta(hours=2):
                    alert = {'vendor': vendor, 'alert': 'stale_reading', 'since': since}
                    if alert not in alerts:
                        alerts.append(alert)
            else:
                data['stale_since'].pop(vendor, None)
            allowed = reading['decision'] in ('start', 'continue')
            running[vendor] = allowed
            return allowed

        def call(item):
            with tempfile.TemporaryDirectory(prefix='call-', dir=run) as scratch:
                request = {k: item[k] for k in ('model', 'vendor', 'effort', 'purpose', 'prompt')}
                request['temp_dir'] = scratch
                started = time.perf_counter()
                try:
                    result = self.dispatch(request)
                except (TimeoutError, subprocess.TimeoutExpired):
                    result = {'status': 'unknown', 'failure_category': 'timeout'}
                except Exception:
                    result = {'status': 'unknown', 'failure_category': 'cli_error'}
                if result.get('status') != 'ok':
                    cause = result.get('failure_category')
                    result['failure_category'] = ('rate_limit' if cause in ('quota', 'rate_limit') else
                                                  'timeout' if cause in ('timeout', 'transport') else 'cli_error')
                result['duration_ms'] = round((time.perf_counter() - started) * 1000)
                return result

        # Check every vendor even on an empty hourly queue, for stale-reading alerts.
        for vendor in VENDORS:
            check(vendor)
        with ThreadPoolExecutor(max_workers=6) as pool:
            futures = {}
            while pending or futures:
                for item in list(pending):
                    vendor = item['vendor']
                    if active[vendor] >= 2 or not check(vendor):
                        continue
                    pending.remove(item)
                    active[vendor] += 1
                    futures[pool.submit(call, item)] = item
                if not futures:
                    break
                done, _ = wait(futures, return_when=FIRST_COMPLETED)
                for future in done:
                    item = futures.pop(future)
                    active[item['vendor']] -= 1
                    result = future.result()
                    task = item['task']
                    record = per_call_record({**result, **item, 'task_id': task['id'],
                                              'task_version': task.get('version')}, self.prices)
                    append_per_call(run, record)
                    records.append(record)
                    if item['purpose'] == 'judge' and result.get('status') == 'ok':
                        group = data['judgments'][item['answer_id']]
                        group['results'][item['vendor']] = result
                        if len(group['results']) == 2:
                            panel = JudgePanel(lambda r: group['results'][r['vendor']])
                            outcomes.append({'answer_id': item['answer_id'],
                                             'grade': panel.grade(task, group['answer'], group['vendor'])})
                            del data['judgments'][item['answer_id']]
                    if result.get('status') != 'ok':
                        if item['attempt'] < 2:
                            pending.insert(0, {**item, 'attempt': item['attempt'] + 1})
                        continue
                    if item['purpose'] == 'answer':
                        if task['grader'] in ('rubric', 'judged'):
                            data['judgments'][item['answer_id']] = {'answer': result['answer'],
                                                                      'vendor': item['vendor'], 'results': {}}
                            for vendor in self.panel.select(item['vendor']):
                                pending.insert(0, {**item, 'vendor': vendor, 'model': self.panel.judges[vendor],
                                                   'effort': 'xhigh' if vendor == 'google' else 'high',
                                                   'purpose': 'judge', 'attempt': 1,
                                                   'prompt': self.panel.prompt(task['rubric'], [result['answer']],
                                                                              task.get('excerpts', ''), task.get('request', ''))})
                        else:
                            outcomes.append({'task_id': task['id'], 'model': item['model'], 'rep': item['rep'],
                                             'grade': grade_answer(Path(task['path']), result['answer'])})
                    # Retain in-flight work until its result and follow-on judges are saved.
                    snapshot = {**data, 'queue': pending + list(futures.values())}
                    temporary = saved.with_suffix('.tmp')
                    temporary.write_text(json.dumps(snapshot, indent=2))
                    temporary.replace(saved)
        saved.write_text(json.dumps(data, indent=2))
        report = {'framework_state': 'provisional', 'calls': records, 'queued': len(pending),
                  'alerts': alerts, 'outcomes': outcomes,
                  'stale_standings': stale_models}
        (run / 'report.json').write_text(json.dumps(report, indent=2))
        return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--state', required=True, type=Path)
    parser.add_argument('--plan', type=Path, help='Explicit approved models/categories/tasks JSON')
    args = parser.parse_args()
    queue = None
    if args.plan:
        plan = json.loads(args.plan.read_text())
        queue = answer_queue(build_jobs(plan['models'], plan['categories']), plan['tasks'])
    args.state.mkdir(parents=True, exist_ok=True)
    with (args.state / 'scheduler.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        Runner(args.state).tick(queue)


if __name__ == '__main__':
    main()
