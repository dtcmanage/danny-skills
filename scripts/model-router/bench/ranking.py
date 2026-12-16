"""Pure leaderboard calculation; no state, network or roster writes.

rank_category takes M01 answer/judge calls, explicit contenders {model, effort,
vendor}, tasks {task_id, task_version}, and grading rows keyed by those identities
plus rep (1..3). Gauntlet rows have grader_pass (bool) and single_judge provenance;
legacy panel rows require exactly two calibrated_scores and rubric_threshold.
Missing grading remains unknown. Costs
include all answer attempts; speed uses the final successful dispatch only.
Community is the complete M03 import_scores result, preserved in provenance.
Design: "Rank intervals describe the final category quality" uses all completed
model tasks/reps; "Only tasks with completed reps for both compared contenders
enter paired comparisons" restricts paired comparisons and paired bootstrap only.
"""
from __future__ import annotations

import math
import random
from statistics import mean, median
from typing import Any

from bench_ledger import PerCallRecord

PROTECTED = {'long-form-writing', 'complex-coding', 'code-review'}


def identity(row: dict[str, Any]) -> tuple[str, str | None]:
    return row['model'], row.get('effort') or None


def rep_key(row: dict[str, Any]) -> tuple[Any, ...]:
    return (*identity(row), row['task_id'], row.get('task_version'), row['rep'])


def rep_pass(grade: dict[str, Any]) -> bool | None:
    """Use explicit pass/fail or legacy two-score evidence; missing stays unknown."""
    if type(grade.get('grader_pass')) is bool:
        return grade['grader_pass']
    scores = grade.get('calibrated_scores', [])
    threshold = grade.get('rubric_threshold')
    if (len(scores) == 2 and all(type(s) in (int, float) and math.isfinite(s) for s in scores)
            and type(threshold) in (int, float) and math.isfinite(threshold)):
        return mean(scores) >= threshold
    return None


def blend(own: float, community: float | None, own_weight: float = .6,
          community_weight: float = .4) -> float:
    if community is None:
        return own
    return (own * own_weight + community * community_weight) / (own_weight + community_weight)


def interval(samples: list[float], confidence: float) -> list[float] | None:
    if not samples:
        return None
    ordered = sorted(samples)
    def quantile(p: float) -> float:
        position = p * (len(ordered) - 1)
        lo = int(position)
        hi = min(lo + 1, len(ordered) - 1)
        return ordered[lo] + (ordered[hi] - ordered[lo]) * (position - lo)
    return [quantile((1 - confidence) / 2), quantile((1 + confidence) / 2)]


def normalized(values: list[float | None], *, invert: bool = False) -> list[float]:
    known = [v for v in values if v is not None]
    low, high = min(known, default=0), max(known, default=0)
    return [0.0 if v is None else 1.0 if low == high else
            (high - v if invert else v - low) / (high - low) for v in values]


def overlap_ranks(rows: list[dict[str, Any]]) -> None:
    for row in rows:
        bounds = row['quality_interval']
        row['quality_rank'] = (1 + sum(other['quality_interval'][0] > bounds[1]
            for other in rows if other['quality_interval'] is not None)) if bounds else None


def pareto_frontier(rows: list[dict[str, Any]]) -> list[dict[str, Any]]:
    valid = [r for r in rows if r['quality'] is not None and r['usd_per_passed'] is not None]
    return [r for r in valid if not any(
        s['quality'] >= r['quality'] and s['usd_per_passed'] <= r['usd_per_passed']
        and (s['quality'] > r['quality'] or s['usd_per_passed'] < r['usd_per_passed'])
        for s in valid)]


def picks(rows: list[dict[str, Any]], category: str,
          holder: tuple[str, str | None] | None = None) -> dict[str, Any]:
    """Pick eligible defaults, retaining the holder on equal selection scores."""
    for row in rows:
        row['default_score'] = None
    eligible = [r for r in rows if r['eligible'] and r['quality_rank'] is not None]
    if not eligible:
        return dict(first=None, second=None, second_below_top_quality_rank=False)
    cost = lambda r: r['usd_per_passed'] if r['usd_per_passed'] is not None else math.inf
    speed = lambda r: r['median_duration_ms'] if r['median_duration_ms'] is not None else math.inf
    def choose(pool: list[dict[str, Any]]) -> dict[str, Any]:
        top = min(r['quality_rank'] for r in pool)
        pool = [r for r in pool if r['quality_rank'] == top]
        metrics = [normalized([r[k] for r in pool], invert=invert) for k, invert in
                   [('quality', False), ('usd_per_passed', True), ('median_duration_ms', True)]]
        scores = [sum(w * metric[i] for w, metric in zip((.6, .25, .15), metrics))
                  for i in range(len(pool))]
        for row, score in zip(pool, scores):
            if row['default_score'] is None:
                row['default_score'] = score
        pool_scores = {identity(row): round(score, 9) for row, score in zip(pool, scores)}
        if category in PROTECTED:
            return min(pool, key=lambda r: (cost(r), speed(r), identity(r) != holder, r['model']))
        frontier = pareto_frontier(pool)
        return min(frontier or pool, key=lambda r: (-pool_scores[identity(r)], identity(r) != holder, cost(r), r['model']))
    first = choose(eligible)
    others = [r for r in eligible if r['vendor'] != first['vendor']]
    second = choose(others) if others else None
    return dict(first=dict(model=first['model'], effort=first.get('effort')),
                second=dict(model=second['model'], effort=second.get('effort')) if second else None,
                second_below_top_quality_rank=bool(second and second['quality_rank'] != first['quality_rank']))


def rank_category(category: str, contenders: list[dict[str, Any]], tasks: list[dict[str, Any]],
                  calls: list[PerCallRecord], grades: list[dict[str, Any]],
                  community: dict[str, Any], *, seed: int, samples: int = 2000,
                  confidence: float = .95, own_weight: float = .6,
                  community_weight: float = .4,
                  holder: tuple[str, str | None] | None = None) -> dict[str, Any]:
    """Compute JSON-safe category standings and paired hierarchical bootstrap CIs.

    Task sampling is shared for each pair; reps resample within each sampled task.
    Per-model intervals use all of that model's completed tasks.
    Paired intervals use the exact pair's
    intersection. Unknown reps never enter a bootstrap denominator.
    """
    if samples < 1 or not 0 < confidence < 1 or min(own_weight, community_weight) < 0 or own_weight + community_weight <= 0:
        raise ValueError('Invalid bootstrap or blend parameters')
    if len({identity(c) for c in contenders}) != len(contenders):
        raise ValueError('Duplicate contender')
    task_keys = [(t['task_id'], t.get('task_version')) for t in tasks]
    if len(set(task_keys)) != len(task_keys):
        raise ValueError('Duplicate task version')
    grading = {rep_key(g): rep_pass(g) for g in grades}
    if len(grading) != len(grades):
        raise ValueError('Duplicate grading evidence')
    rng = random.Random(seed)
    rows, data = [], []
    for contender in contenders:
        own_calls = [c for c in calls if c['role'] == 'answer' and identity(c) == identity(contender)
                     and (c['task_id'], c.get('task_version')) in task_keys and c['rep'] in (1, 2, 3)]
        completed_calls, by_task = [], {}
        for task in task_keys:
            values = []
            for rep in (1, 2, 3):
                key = (*identity(contender), *task, rep)
                attempts = [c for c in own_calls if rep_key(c) == key]
                final = max(attempts, key=lambda c: c['attempt'], default=None)
                passed = grading.get(key)
                if final and final['outcome'] == 'ok' and passed is not None:
                    completed_calls.append(final)
                    values.append(int(passed))
            if values:
                by_task[task] = values
        data.append(by_task)
        completed = sum(map(len, by_task.values()))
        passed = sum(map(sum, by_task.values()))
        public = next((r for r in community.get('records', []) if identity(r) == identity(contender)
                       and r['category'] == category), None)
        public_score = public['community_score'] if public else None
        own = passed / completed if completed else None
        costs = [c['api_equivalent_usd'] for c in own_calls]
        tokens = [c['tokens'].get('output') for c in own_calls]
        total = sum(costs) if costs and all(v is not None for v in costs) else None
        output = sum(tokens) if tokens and all(v is not None for v in tokens) else None
        durations = [c['duration_ms'] for c in completed_calls if c['duration_ms'] is not None]
        ttft = [c['time_to_first_token_ms'] for c in completed_calls if c['time_to_first_token_ms'] is not None]
        required = len(tasks) * 3
        rows.append(dict(**contender, required=required, completed=completed, passed=passed,
            unknown=required-completed, coverage=completed/required if required else 0,
            eligible=bool(required and completed/required >= .9), own_quality=own,
            community_score=public_score, community=public,
            quality=blend(own, public_score, own_weight, community_weight) if own is not None else None,
            suite_cost_usd=total, usd_per_passed=total/passed if passed and total is not None else None,
            answer_tokens_per_passed=output/passed if passed and output is not None else None,
            cost_unknown=total is None, zero_passes=passed == 0, median_duration_ms=median(durations) if durations else None,
            median_ttft_ms=median(ttft) if ttft else None,
            dispatch_failures=sum(c['outcome'] != 'ok' for c in own_calls),
            retries=sum(c['attempt'] > 1 for c in own_calls)))
    def draw(table: dict, selected: list) -> float:
        values = [rng.choice(table[t]) for t in selected for _ in table[t]]
        return mean(values)
    for i, row in enumerate(rows):
        shared = sorted(data[i])
        boot = [blend(draw(data[i], rng.choices(shared, k=len(shared))), row['community_score'],
                      own_weight, community_weight) for _ in range(samples)] if shared else []
        row['quality_interval'] = interval(boot, confidence)
        row['own_quality_interval'] = interval([draw(data[i], rng.choices(shared, k=len(shared)))
            for _ in range(samples)], confidence) if shared else None
    paired = []
    for i in range(len(rows)):
        for j in range(i + 1, len(rows)):
            shared = sorted(data[i].keys() & data[j].keys())
            diffs = []
            for _ in range(samples if shared else 0):
                selected = rng.choices(shared, k=len(shared))
                diffs.append(blend(draw(data[i], selected), rows[i]['community_score'], own_weight, community_weight)
                             - blend(draw(data[j], selected), rows[j]['community_score'], own_weight, community_weight))
            paired.append(dict(left=dict(zip(('model', 'effort'), identity(rows[i]))),
                               right=dict(zip(('model', 'effort'), identity(rows[j]))),
                               shared_tasks=[list(t) for t in shared], difference_interval=interval(diffs, confidence)))
    overlap_ranks(rows)
    frontier = pareto_frontier(rows)
    for row in rows:
        row['pareto'] = row in frontier
    for metric in ('usd_per_passed', 'answer_tokens_per_passed'):
        for row in rows:
            value = row[metric]
            row[metric + '_rank'] = (1 + sum(r[metric] is not None and r[metric] < value
                for r in rows)) if value is not None else len(rows)
    selection = picks(rows, category, holder)
    return dict(schema_version=1, dimension_framework=community.get('dimension_framework', 'provisional'),
                category=category, seed=seed, samples=samples, confidence=confidence,
                own_weight=own_weight, community_weight=community_weight,
                models=rows, paired_comparisons=paired, **selection)


def overall_view(categories: list[dict[str, Any]], contenders: list[dict[str, Any]]) -> dict[str, Any]:
    """Equal category weights over the intersection scored by every listed contender."""
    shared = []
    totals = {identity(c): [[], [], []] for c in contenders}
    for category in categories:
        lookup = {identity(r): r for r in category['models']}
        if not totals or not all(k in lookup and lookup[k]['quality'] is not None for k in totals):
            continue
        shared.append(category['category'])
        for index, (metric, invert) in enumerate([('quality', False), ('usd_per_passed', True), ('median_duration_ms', True)]):
            for key, value in zip(totals, normalized([lookup[k][metric] for k in totals], invert=invert)):
                totals[key][index].append(value)
    return dict(available=bool(shared), label='Equal weight per shared category' if shared else 'Overall unavailable: no shared scored categories',
                categories=shared, models=[dict(model=k[0], effort=k[1], quality=mean(v[0]),
                    cost=mean(v[1]), speed=mean(v[2]), score=.6*mean(v[0])+.25*mean(v[1])+.15*mean(v[2]))
                    for k, v in totals.items()] if shared else [])


def gauntlet_grades(report: dict[str, Any]) -> list[dict[str, Any]]:
    """Join completed outcomes to answer identities; paused/failed/probe rows stay unscored."""
    answers = {c.get('answer_id'): c for c in report.get('calls', [])
               if c.get('role') == 'answer' and c.get('outcome') == 'ok' and c.get('answer_id')}
    rows = []
    for outcome in report.get('outcomes', []):
        call = answers.get(outcome.get('answer_id')) or outcome.get('identity')
        grade = outcome.get('grade', {})
        if call is None or outcome.get('probe') or grade.get('status') not in ('ok', 'pass', 'fail'):
            continue
        passed = grade.get('passed') if grade.get('status') == 'ok' else grade['status'] == 'pass'
        if type(passed) is bool:
            rows.append({**{k: call.get(k) for k in ('model', 'effort', 'task_id', 'task_version', 'rep')},
                         'grader_pass': passed, 'single_judge': grade.get('single_judge', False)})
    return rows
