"""Durable spare-window gauntlet queue. State is explicit; no implicit live run.
Real CLI calls use Invoke-BenchCli's own temp dir; request temp_dir is for fakes."""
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

from bench_engine import grade_answer, judge_score
from bench_ledger import append_per_call, per_call_record
from google_transport import call as google_call
from judge_panel import JudgePanel, anchor_indices
from spare_window import decide
from task_versions import task_version, scoreable_tasks

VENDORS = ('claude', 'codex', 'google')


def stale(last_run, now):
    """Missing or six-week-old standings need a freshness marker."""
    if not last_run:
        return True
    stamp = datetime.fromisoformat(last_run)
    return now - (stamp if stamp.tzinfo else stamp.replace(tzinfo=timezone.utc)) >= timedelta(weeks=6)


def build_jobs(models, categories):
    """Best category is highest category_scores value, ties in plan order.

    category_scores is the model's existing measured category data. Without it,
    use the first category in plan order. Probe three tasks once per effort.
    """
    jobs = []
    for model in models:
        for category in model.get('categories', categories):
            jobs.append({**model, 'category': category, 'probe': False})
        if model.get('arrival') and model.get('categories', categories):
            scores = model.get('category_scores', {})
            best = max(model.get('categories', categories), key=lambda c: scores.get(c, float('-inf')))
            for effort in model.get('probe_efforts', []):
                jobs.append({**model, 'category': best, 'effort': effort, 'probe': True})
    return sorted(jobs, key=lambda j: (not j.get('arrival', False), j.get('last_run') or '',
                                      j['model'], j['category'], j['probe']))


def answer_queue(jobs, tasks):
    queue = []
    for job in jobs:
        selected = [t for t in tasks if t['category'] == job['category']]
        if job['probe']:
            selected = selected[:3]
        for task in selected:
            for rep in (range(1, 2) if job['probe'] else range(1, 4)):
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
                            timeout=600)
    if result.returncode:
        return {'status': 'unknown', 'failure_category': 'cli_error'}
    return json.loads(result.stdout)


class Runner:
    """One process owns the queue; up to two answer/judge calls per vendor."""

    def __init__(self, state, *, dispatch=transport, gate=decide,
                 clock=lambda: datetime.now(timezone.utc), prices=None, model_names=(), allowed_tasks=None):
        self.allowed_tasks = allowed_tasks
        self.state = Path(state)
        self.dispatch, self.gate, self.clock = dispatch, gate, clock
        self.prices = prices or {}
        self.panel = JudgePanel(dispatch, model_names=tuple(model_names))

    def judge_request(self, vendor, task, answer):
        """Capture the panel's request, including its configured effort logic."""
        requests = []
        panel = JudgePanel(lambda request: requests.append(request) or {'status': 'unknown'},
                           judges=self.panel.judges, effort=self.panel.effort)
        panel._score(vendor, task, answer)
        return requests[0]

    def tick(self, queue=None):
        self.state.mkdir(parents=True, exist_ok=True)
        saved = self.state / 'queue.json'
        data = json.loads(saved.read_text()) if saved.exists() else {'queue': [], 'stale_since': {}, 'judgments': {}}
        if queue is not None:
            submitted = data.setdefault('submitted_plans', [])
            fresh = [i for i in queue if not i.get('cycle_id') or i['cycle_id'] not in submitted]
            data['queue'].extend(fresh)
            submitted.extend(sorted({i['cycle_id'] for i in fresh if i.get('cycle_id')}))
            data['queue'].sort(key=lambda i: (i['purpose'] != 'judge',
                                              not i.get('arrival', False), i.get('last_run', '')))
        if self.allowed_tasks is not None:
            data['queue'] = [i for i in data['queue'] if i['task']['id'] in self.allowed_tasks]
        candidates = [i for i in (queue or []) if i['purpose'] == 'answer' and i['task']['grader'] in ('rubric', 'judged')]
        for category in {i['task']['category'] for i in candidates}:
            rows = [i for i in candidates if i['task']['category'] == category]
            for index in anchor_indices([{'id': i['answer_id'], 'vendor': i['vendor']} for i in rows], '0'):
                rows[index]['anchor'] = True
        self.panel.names += tuple(i['model'] for i in data['queue'])
        def save(inflight=()):
            temporary = saved.with_suffix('.tmp')
            temporary.write_text(json.dumps({**data, 'queue': data['queue'] + list(inflight)}, indent=2))
            temporary.replace(saved)
        save()
        pending = data['queue']
        deferred = []
        stale_models = sorted({i['model'] for i in pending if i.get('stale')})
        run = self.state / 'runs' / uuid4().hex
        run.mkdir(parents=True)
        active = {v: 0 for v in VENDORS}
        running = {v: False for v in VENDORS}
        records, outcomes, alerts = [], [], []

        google_readable = False
        batch_deadline = time.monotonic() + 18 * 3600

        def check(vendor):
            nonlocal google_readable
            now = self.clock()
            reading = self.gate(vendor, running=running[vendor], now=now)
            if vendor == 'google':
                google_readable = reading['reason'] in ('within_window', 'spare_allowance',
                    'outside_window', 'reset_expired', 'vendor_blocked', 'safety_margin', 'below_start_threshold')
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
                request['completion_lock_dir'] = str(self.state.resolve())
                started = time.perf_counter()
                try:
                    result = self.dispatch(request)
                except (TimeoutError, subprocess.TimeoutExpired):
                    result = {'status': 'unknown', 'failure_category': 'timeout'}
                except Exception:
                    result = {'status': 'unknown', 'failure_category': 'cli_error'}
                if not isinstance(result, dict) or (result.get('status') == 'ok' and not isinstance(result.get('answer'), str)):
                    result = {'status': 'unknown', 'failure_category': 'cli_error', 'detail': 'malformed reply'}
                if result.get('status') != 'ok':
                    cause = result.get('failure_category')
                    result['failure_category'] = ('rate_limit' if cause in ('quota', 'rate_limit') else
                                                  'timeout' if cause in ('timeout', 'transport') else
                                                  'identity' if cause == 'identity' else 'cli_error')
                result['duration_ms'] = round((time.perf_counter() - started) * 1000)
                return result

        # Check every vendor even on an empty hourly queue, for stale-reading alerts.
        decisions = {vendor: check(vendor) for vendor in VENDORS}
        gate_error = None
        with ThreadPoolExecutor(max_workers=6) as pool:
            futures = {}
            while pending or futures:
                pending.sort(key=lambda i: (i['purpose'] != 'judge', not i.get('arrival', False), i.get('last_run', '')))
                for item in list(pending):
                    vendor = item['vendor']
                    if (time.monotonic() >= batch_deadline or
                            (item['purpose'] == 'judge' and not google_readable) or
                            active[vendor] >= 2 or not decisions[vendor]):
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
                    try:
                        result = future.result()
                        task = item['task']
                        if item['purpose'] == 'judge' and result.get('status') == 'ok':
                            try:
                                judge_score(task['rubric'], result['answer'])
                            except (ValueError, KeyError, TypeError):
                                result = {**result, 'status': 'unknown', 'failure_category': 'cli_error', 'detail': 'malformed judge reply'}
                        record = per_call_record({**result, **item, 'task_id': task['id'],
                                                  'task_version': task_version(Path(task['path']))}, self.prices)
                        record['cli_version'] = result.get('cli_version')
                        record['answer_id'] = item['answer_id']
                        append_per_call(run, record)
                        if result.get('completion_failure'):
                            outcomes.append({'answer_id': item['answer_id'], **result['completion_failure']})
                        records.append(record)
                        if item['purpose'] == 'judge' and result.get('status') == 'ok':
                            group = data['judgments'][item['answer_id']]
                            group['results'][item['vendor']] = result
                            if len(group['results']) == len(group.get('expected', self.panel.select(group['vendor']))):
                                panel = JudgePanel(lambda r: group['results'][r['vendor']])
                                try:
                                    grade = panel.grade(task, group['answer'], group['vendor'])
                                except Exception as exc:
                                    group['status'] = 'failed'
                                    outcomes.append({'answer_id': item['answer_id'], 'status': 'failed',
                                                     'failure_category': 'grading', 'detail': type(exc).__name__ + ': ' + str(exc)})
                                else:
                                    outcomes.append({'answer_id': item['answer_id'],
                                                     'probe': item.get('probe', False), 'identity': group.get('identity'), 'rubric_threshold': task['rubric']['threshold'], 'grade': grade})
                                    if group.get('anchor'):
                                        group['status'] = 'complete'
                                    else:
                                        del data['judgments'][item['answer_id']]
                        if result.get('status') != 'ok':
                            if item['purpose'] == 'judge':
                                deferred.append({**item, 'attempt': item['attempt'] + 1})
                                data['judgments'][item['answer_id']]['status'] = 'paused'
                                outcomes.append({'answer_id': item['answer_id'], 'status': 'paused'})
                            elif item['attempt'] < 2:
                                pending.insert(0, {**item, 'attempt': item['attempt'] + 1})
                            continue
                        if item['purpose'] == 'answer':
                            if task['grader'] in ('rubric', 'judged'):
                                data['judgments'][item['answer_id']] = {'answer': result['answer'],
                                                                          'vendor': item['vendor'], 'results': {}, 'task': task,
                                                                          'identity': {k: record.get(k) for k in ('model', 'effort', 'task_id', 'task_version', 'rep')},
                                                                          'anchor': item.get('anchor', False),
                                                                          'expected': list(VENDORS) if item.get('anchor') else self.panel.select(item['vendor'])}
                                for vendor in data['judgments'][item['answer_id']]['expected']:
                                    pending.insert(0, {**item, 'vendor': vendor, 'model': self.panel.judges[vendor],
                                                       'effort': self.judge_request(vendor, task, result['answer'])['effort'],
                                                       'purpose': 'judge', 'attempt': 1,
                                                       'prompt': self.panel.prompt(task['rubric'], [result['answer']],
                                                                                  task.get('excerpts', ''), task.get('request', ''))})
                            else:
                                outcomes.append({'answer_id': item['answer_id'], 'task_id': task['id'], 'model': item['model'], 'rep': item['rep'],
                                                 'probe': item.get('probe', False), 'grade': grade_answer(Path(task['path']), result['answer'])})
                    except Exception as exc:
                        outcomes.append({'answer_id': item['answer_id'], 'status': 'failed',
                                         'failure_category': 'cli_error', 'detail': type(exc).__name__ + ': ' + str(exc)})
                        if item['purpose'] == 'judge':
                            deferred.append({**item, 'attempt': item['attempt'] + 1})
                            data['judgments'][item['answer_id']]['status'] = 'paused'
                    finally:
                        save(list(futures.values()) + deferred)
                if gate_error is None:
                    try:
                        decisions = {vendor: check(vendor) for vendor in VENDORS}
                    except Exception as exc:
                        gate_error = exc
                        decisions = dict.fromkeys(VENDORS, False)
        pending.extend(deferred)
        save()
        calibration = {}
        anchors = [a for a in data['judgments'].values() if a.get('anchor')]
        for category in {a['task']['category'] for a in anchors}:
            rows = [a for a in anchors if a['task']['category'] == category]
            if google_readable and all(len(a['results']) == 3 for a in rows):
                replies = iter([a['results'][v] for a in rows for v in self.panel.judges])
                panel = JudgePanel(lambda r: next(replies))
                try:
                    calibrated = panel.calibrate(rows)
                    calibrated['offsets'] = {v: float(x) for v, x in calibrated['offsets'].items()}
                except Exception as exc:
                    calibrated = {'status': 'failed', 'cause': type(exc).__name__ + ': ' + str(exc)}
                calibration[category] = calibrated
        report = {'calibration': calibration, 'framework_state': 'provisional', 'calls': records, 'queued': len(pending),
                  'alerts': alerts, 'outcomes': outcomes,
                  'stale_standings': stale_models}
        (run / 'report.json').write_text(json.dumps(report, indent=2))
        if gate_error is not None:
            raise gate_error
        return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--state', required=True, type=Path)
    parser.add_argument('--tasks', type=Path, default=Path(__file__).with_name('tasks'))
    parser.add_argument('--private', type=Path)
    parser.add_argument('--approval', type=Path)
    parser.add_argument('--plan', type=Path, help='Explicit approved models/categories/tasks JSON')
    args = parser.parse_args()
    approval_path = args.approval or args.state / 'golden-approval.json'
    approval = json.loads(approval_path.read_text()) if approval_path.exists() else {}
    from auto_plan import eligible_tasks
    allowed = set(scoreable_tasks(args.tasks, approval, args.private))
    if (args.state / 'bank-freeze.json').exists():
        allowed |= eligible_tasks(args.state, args.tasks, approval, args.private)
    queue = None
    model_names = ()
    if args.plan:
        plan = json.loads(args.plan.read_text())
        model_names = tuple(m['model'] for m in plan['models'])
        queue = answer_queue(build_jobs(plan['models'], plan['categories']),
                             [t for t in plan['tasks'] if t['id'] in allowed])
        if plan.get('cycle_id'):
            for item in queue:
                item['cycle_id'] = plan['cycle_id']
    args.state.mkdir(parents=True, exist_ok=True)
    with (args.state / 'scheduler.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        Runner(args.state, model_names=model_names, allowed_tasks=allowed, prices=json.loads(
            (Path(__file__).resolve().parents[3] / 'references/model-router/api-prices.json').read_text())).tick(queue)


if __name__ == '__main__':
    main()
