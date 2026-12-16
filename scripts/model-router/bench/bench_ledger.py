"""Bench ledger: one row per finished comparison tier, appended automatically by the engine.

The ledger (`<state>/bench/ledger.jsonl`) is the long-run statistics record for the internal
benchmark: what was compared, how it went, how long it took, what it cost, and how much weekly
quota it moved. Reports stay the evidence; the ledger is the thing to chart over time.

    python bench_ledger.py --state <state> --summary            # table of rows, newest last
    python bench_ledger.py --state <state> --backfill <report.json> [...]
"""
from __future__ import annotations

import argparse
import json
import math
import re
import threading
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Literal, TypedDict

from bench_outcomes import score_counts


class PerCallRecord(TypedDict):
    """Persisted measurement for one dispatch attempt, attributed to its own model.

    Tokens are provider observations, never estimates. Missing measurements/prices
    are null. ``provider_usage`` retains cache-write buckets for vendor rollups;
    ``tokens.cached`` maps the provider's cached_input or cache_read bucket.
    Duration starts at dispatch, after queue/quota wait. Attempt numbers separate
    engine retries; transport-internal retries remain in provider usage evidence.
    Legacy unversioned tasks use a content hash as task_version.
    """
    model: str
    resolved_model: str | None
    vendor: str
    effort: str | None
    role: Literal['answer', 'judge']
    task_id: str | None
    task_version: str | int | None
    rep: int | None
    attempt: int
    tokens: dict[str, int | float | None]
    provider_usage: dict[str, int | float] | None
    usage_partial: bool
    api_equivalent_usd: float | None
    time_to_first_token_ms: int | float | None
    duration_ms: int | float | None
    outcome: str
    failure_category: str | None


def per_call_record(call: dict[str, Any], prices: dict[str, Any]) -> PerCallRecord:
    """Normalize one call and price observed usage with the existing list rates."""
    usage = call.get('usage')
    if (not isinstance(usage, dict) or not {'input', 'output'} <= usage.keys()
            or any(type(v) not in (int, float) or not math.isfinite(v) or v < 0 for v in usage.values())):
        usage = None
    model = call.get('resolved_model', call['model'])
    identity = call.get('identity')
    if call.get('failure_category') == 'identity' or (isinstance(identity, dict) and identity.get('comparison_valid') is False):
        model = None
    models = prices.get('models', {})
    entry = models.get(model, models.get(re.sub(r'-\d{8}$', '', model), {})) if isinstance(model, str) else {}
    rates = entry.get('prices_usd_per_mtok', {})
    cost, priced = 0.0, usage is not None and isinstance(model, str)
    for key, value in (usage or {}).items():
        rate = None if call['vendor'] == 'claude' and key == 'cache_write' else rates.get(key)
        if value and (type(rate) not in (int, float) or not math.isfinite(rate) or rate < 0):
            priced = False
        elif type(rate) in (int, float) and math.isfinite(rate) and rate >= 0:
            cost += value * rate / 1_000_000
    observed = usage or {}
    purpose = call.get('purpose')
    if purpose not in ('answer', 'judge'):
        raise ValueError(f"unsupported call purpose: {purpose!r}")
    return PerCallRecord(
        model=call['model'], resolved_model=model, vendor=call['vendor'], effort=call.get('effort'),
        role=purpose,
        task_id=call.get('task_id'), task_version=call.get('task_version'), rep=call.get('rep'),
        attempt=call.get('attempt', 1),
        tokens={'input': observed.get('input'),
                'cached': observed.get('cached_input', observed.get('cache_read')),
                'output': observed.get('output')},
        provider_usage=usage, usage_partial=bool(call.get('usage_partial', call.get('status') == 'unknown')),
        api_equivalent_usd=cost if priced else None,
        time_to_first_token_ms=call.get('time_to_first_token_ms'), duration_ms=call.get('duration_ms'),
        outcome=call.get('status', 'unknown'), failure_category=call.get('failure_category'))


_CALL_WRITE_LOCK = threading.Lock()


def append_per_call(run: Path, record: PerCallRecord) -> None:
    """Persist each completed dispatch immediately, including failed attempts.

    The run directory owns per-calls.jsonl; its report/ledger row identifies the
    run, avoiding changes to the existing report calls consumed by older tools.
    """
    with _CALL_WRITE_LOCK:
        with (run / 'per-calls.jsonl').open('a', encoding='utf-8') as stream:
            stream.write(json.dumps(record, ensure_ascii=False) + '\n')


def scored_ranked_rounds(quality: Any) -> int | None:
    """Count only rounds with both judges scored; absent evidence stays absent."""
    if not isinstance(quality, dict) or not isinstance(quality.get('tasks'), list):
        return None
    return sum(len(rep.get('judges', [])) == 2 and all(
        judge.get('reply') in ('a', 'b', 'no_difference') for judge in rep['judges'])
        for task in quality['tasks'] for rep in task.get('reps', []))


def historical_ranked_rounds(bench_state: Path, row: dict[str, Any]) -> int | None:
    """Older ledger rows keep ranked evidence in their existing tier report."""
    count = row.get('scored_ranked_rounds')
    if type(count) is int:
        return count
    count = scored_ranked_rounds(row.get('quality_verdict'))
    if count is not None:
        return count
    run_id = row.get('run_id')
    if not isinstance(run_id, str) or not run_id or any(c not in '0123456789abcdef' for c in run_id):
        return None
    try:
        report = json.loads((bench_state / 'runs' / run_id / 'report.json').read_text(encoding='utf-8'))
    except (OSError, ValueError):
        return None
    for tier in report.get('tiers') or [report]:
        if tier.get('tier', 'standard') == row.get('tier', 'standard'):
            return scored_ranked_rounds(tier.get('quality_verdict'))
    return None


def _percent(reading: Any) -> float | None:
    if not isinstance(reading, dict):
        return None
    usage = reading.get('usage', reading)
    value = usage.get('used_percent') if isinstance(usage, dict) else None
    return float(value) if isinstance(value, (int, float)) else None


def _lane(result: dict[str, Any], vendor: str) -> dict[str, Any]:
    data = (result.get('telemetry') or {}).get(vendor) or {}
    calls = [c for c in result.get('calls', []) if c.get('vendor') == vendor]
    timed = sorted(c['duration_ms'] for c in calls if isinstance(c.get('duration_ms'), int))
    before, after = _percent(data.get('quota_before')), _percent(data.get('quota_after'))
    return {
        'calls': len(calls),
        'answer_calls': sum(c.get('purpose') == 'answer' for c in calls),
        'judge_calls': sum(c.get('purpose') != 'answer' for c in calls),
        'dispatch_failures': sum(c.get('status') != 'ok' for c in calls),
        'measured_calls': data.get('measured_calls'),
        'tokens': data.get('tokens') or {},
        'priced_subtotal_usd': round(float(data.get('priced_subtotal_usd') or 0.0), 4),
        'unpriced_calls': data.get('unpriced_calls'),
        'duration_ms_total': sum(timed) if timed else None,
        'duration_ms_p50': timed[len(timed) // 2] if timed else None,
        'duration_ms_max': timed[-1] if timed else None,
        'quota_before_percent': before,
        'quota_after_percent': after,
        'quota_points_moved': round(after - before, 2) if before is not None and after is not None else None,
    }


def ledger_row(result: dict[str, Any]) -> dict[str, Any]:
    """Flatten one tier result (or a single-tier job result) into a ledger row."""
    configurations = result.get('configurations') or {}
    tables = {name: result.get(name) for name in ('candidate', 'incumbent', 'effort_down', 'effort_up')}
    quality = result.get('quality_verdict') or {}
    rows = result.get('outcomes', [])
    return {
        'at_utc': result.get('finished_at_utc') or datetime.now(timezone.utc).isoformat(),
        'run_id': Path(result['report_paths']['json']).parent.name if result.get('report_paths') else None,
        'job': result.get('job'), 'tier': result.get('tier', 'standard'), 'trigger': result.get('trigger'),
        'candidate': configurations.get('candidate'), 'incumbent': configurations.get('incumbent'),
        'bank_sha256': result.get('task_bank_sha256'),
        'judges': result.get('judge_pair'), 'judge_effort': result.get('judge_effort'),
        'shadow': result.get('shadow'), 'halted': bool(result.get('halted')),
        'status': result.get('status', 'completed'), 'halt_reason': result.get('halt_reason'),
        'blocked_vendor': result.get('blocked_vendor'),
        'resume_after_utc': result.get('resume_after_utc'),
        'resume_after_source': result.get('resume_after_source'),
        'gate': result.get('gate'), 'raw_gate': result.get('raw_gate'),
        'tied': result.get('tied'), 'better': result.get('better'),
        'shortfall_tasks': result.get('shortfall_tasks'),
        'effort_down_qualified': result.get('effort_down_qualified'),
        'effort_up_qualified': result.get('effort_up_qualified'),
        'quality_verdict': quality.get('verdict') if isinstance(quality, dict) else None,
        'scored_ranked_rounds': scored_ranked_rounds(quality),
        'tasks': {name: {**score_counts(t for t in table.get('tasks', []) if not t.get('uninformative')),
                         'unknown': table.get('unknown'), 'count': len(table.get('tasks', []))}
                  for name, table in tables.items() if isinstance(table, dict)},
        'per_call_path': str(Path(result['report_paths']['json']).parent / 'per-calls.jsonl') if result.get('report_paths') else None,
        'answer_reps': len(rows),
        'private_reps': sum(bool(r.get('private')) for r in rows),
        'fabrications': result.get('fabrications'),
        'started_at_utc': result.get('started_at_utc'),
        'wall_seconds': result.get('wall_seconds'),
        'claude': _lane(result, 'claude'), 'codex': _lane(result, 'codex'),
        'spend_rules': [r.get('rule') for r in (result.get('spend') or {}).get('rules_in_force', [])],
    }


def append_ledger(bench_state: Path, result: dict[str, Any]) -> list[dict[str, Any]]:
    """Append a row per tier (or one row for a single-tier job). Never raises into the engine."""
    rows = [ledger_row(tier) for tier in result.get('tiers') or [result]]
    try:
        bench_state.mkdir(parents=True, exist_ok=True)
        with (bench_state / 'ledger.jsonl').open('a', encoding='utf-8') as stream:
            for row in rows:
                stream.write(json.dumps(row, ensure_ascii=False) + '\n')
    except OSError:
        pass
    return rows


def read_ledger(bench_state: Path) -> list[dict[str, Any]]:
    path = bench_state / 'ledger.jsonl'
    if not path.exists():
        return []
    rows = [json.loads(line) for line in path.read_text(encoding='utf-8').splitlines() if line.strip()]
    for row in rows:
        tables = row.get('tasks') or {}
        ranked_rounds = historical_ranked_rounds(bench_state, row)
        if (ranked_rounds is not None and ranked_rounds < 3) or any(
                not isinstance(tables.get(side), dict) or
                sum(tables[side].get(key, 0) or 0 for key in ('passed', 'failed')) == 0
                for side in ('candidate', 'incumbent')):
            row.update(quality_verdict='unknown', tied=False, better=None)
    return rows


def summary_lines(rows: list[dict[str, Any]]) -> list[str]:
    lines = ['| Finished (UTC) | Job/tier | Candidate vs incumbent | Gate | Verdict | Wall | Calls C/X | USD (priced) | Quota moved C/X |',
             '| --- | --- | --- | --- | --- | --- | --- | --- | --- |']
    for row in rows:
        c, x = row.get('claude', {}), row.get('codex', {})
        verdict = ('unknown' if row.get('quality_verdict') == 'unknown' else
                   'tied' if row.get('tied') else (row.get('better') or ('halted' if row.get('halted') else '-')))
        cfg = lambda k: f"{(row.get(k) or {}).get('model')}/{(row.get(k) or {}).get('effort')}"
        wall = row.get('wall_seconds')
        lines.append(f"| {str(row.get('at_utc', ''))[:16]} | {row.get('job')}/{row.get('tier')} | {cfg('candidate')} vs {cfg('incumbent')} | "
                     f"{row.get('gate')} | {verdict} | {f'{wall / 60:.0f} min' if isinstance(wall, (int, float)) else '-'} | "
                     f"{c.get('calls')}/{x.get('calls')} | {c.get('priced_subtotal_usd', 0) + x.get('priced_subtotal_usd', 0):.2f} | "
                     f"{c.get('quota_points_moved')}/{x.get('quota_points_moved')} |")
    return lines


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--state', required=True, help='router state directory')
    parser.add_argument('--backfill', nargs='*', default=[], help='report.json files to append (skips run ids already present)')
    parser.add_argument('--summary', action='store_true')
    arguments = parser.parse_args()
    bench_state = Path(arguments.state) / 'bench'
    if arguments.backfill:
        present = {(row.get('run_id'), row.get('tier')) for row in read_ledger(bench_state)}
        for report in arguments.backfill:
            result = json.loads(Path(report).read_text(encoding='utf-8'))
            tiers = result.get('tiers') or [result]
            fresh = [t for t in tiers if (Path(t['report_paths']['json']).parent.name, t.get('tier', 'standard')) not in present]
            if fresh:
                present.update((row['run_id'], row['tier']) for row in append_ledger(bench_state, {'tiers': fresh}))
            print(f'{report}: {len(fresh)} row(s) appended')
    if arguments.summary:
        print('\n'.join(summary_lines(read_ledger(bench_state))))


if __name__ == '__main__':
    main()
