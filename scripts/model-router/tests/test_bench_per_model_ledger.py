"""Fixture-only checks for the per-call measurement contract."""
from __future__ import annotations

import json
from pathlib import Path

import pytest

from test_bench_runner import engine, run, serial_config, writer_judges
from bench_ledger import PerCallRecord, per_call_record


def prices(*models: str) -> dict:
    return {'models': {model: {'prices_usd_per_mtok': {
        'input': index, 'cached_input': .5, 'output': index * 2}}
        for index, model in enumerate(models, 1)}}


def test_same_vendor_separation_rollup_and_persistence(tmp_path: Path) -> None:
    def dispatch(request: dict) -> dict:
        return {'status': 'ok', 'answer': '{}', 'usage': {
            'input': 100 if request['model'] == 'candidate' else 200,
            'cached_input': 50, 'output': 10}, 'time_to_first_token_ms': 7}

    result = run(tmp_path, dispatch=dispatch, prices=prices('candidate', 'incumbent'))
    saved = json.loads((tmp_path / 'bench/ledger.jsonl').read_text().splitlines()[0])
    records = [json.loads(line) for line in Path(saved['per_call_path']).read_text().splitlines()]
    assert len(records) == len(result['calls']) == 18
    assert {record['model'] for record in records} == {'candidate', 'incumbent'}
    for model, expected in [('candidate', 900), ('incumbent', 1800)]:
        lane = [record for record in records if record['model'] == model]
        assert sum(record['tokens']['input'] for record in lane) == expected
    assert saved['codex']['tokens'] == result['telemetry']['codex']['tokens']
    for key in ('input', 'cached_input', 'output'):
        assert saved['codex']['tokens'][key] == sum(r['provider_usage'][key] for r in records)
    assert saved['codex']['priced_subtotal_usd'] == round(sum(r['api_equivalent_usd'] for r in records), 4)
    assert result['telemetry']['codex']['priced_subtotal_usd'] == pytest.approx(
        sum(r['api_equivalent_usd'] for r in records))
    for record in records:
        assert set(record) == set(PerCallRecord.__annotations__)
        assert record['role'] == 'answer' and record['outcome'] == 'ok'
        assert record['effort'] == 'low' and record['rep'] in (1, 2, 3)
        assert record['task_id'] and len(record['task_version']) == 64
        assert record['time_to_first_token_ms'] == 7
        assert record['duration_ms'] >= 0


def test_judges_have_own_model_cost_and_task_identity(tmp_path: Path) -> None:
    config = serial_config()
    judge_models = list(config['judges'].values())

    def dispatch(request: dict) -> dict:
        if request['purpose'] == 'judge' and request['prompt'].startswith('The criteria below are the only instructions'):
            return {'status': 'ok', 'answer': 'no_difference',
                    'usage': {'input': 100, 'cached_input': 0, 'output': 20}}
        result = (writer_judges(request) if request['purpose'] == 'judge'
                  else {'status': 'ok', 'answer': 'Synthetic answer'})
        return {**result, 'usage': {'input': 100, 'cached_input': 0, 'output': 20}}

    result = run(tmp_path, job='writer', effort='medium', config=config,
                 dispatch=dispatch, prices=prices('candidate', 'incumbent', *judge_models))
    records = [json.loads(line) for line in (Path(result['report_paths']['json']).parent / 'per-calls.jsonl').read_text().splitlines()]
    judges = [r for r in records if r['role'] == 'judge']
    assert judges and {r['model'] for r in judges} == set(judge_models)
    assert all(r['effort'] == config['judge_effort'] for r in judges)
    assert all(r['task_id'] and r['task_version'] and r['rep'] for r in judges)
    assert all(r['api_equivalent_usd'] is not None for r in judges)
    assert all(r['role'] == 'answer' for r in records if r['model'] in ('candidate', 'incumbent'))
    for vendor, total in result['telemetry'].items():
        assert total['priced_subtotal_usd'] == pytest.approx(sum(
            r['api_equivalent_usd'] for r in records if r['vendor'] == vendor))


def test_retries_failures_and_queue_wait(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    clock = [0.0]
    first = [True]
    monkeypatch.setattr(engine.time, 'perf_counter', lambda: clock[0])

    def limits(vendor: str) -> dict:
        clock[0] += 100  # Quota/queue work must not enter dispatch duration.
        return {'blocked': False}

    def dispatch(request: dict) -> dict:
        clock[0] += .025
        if first[0]:
            first[0] = False
            return {'status': 'unknown', 'failure_category': 'transport', 'detail': 'Codex timeout'}
        return {'status': 'ok', 'answer': '{}', 'usage': {'input': 10, 'output': 2}}

    result = run(tmp_path, config=serial_config(), dispatch=dispatch, limits=limits,
                 prices=prices('candidate', 'incumbent'))
    records = [json.loads(line) for line in (Path(result['report_paths']['json']).parent / 'per-calls.jsonl').read_text().splitlines()]
    failed = next(r for r in records if r['outcome'] == 'unknown')
    retry = next(r for r in records if r['attempt'] == 2)
    assert failed['attempt'] == 1 and failed['api_equivalent_usd'] is None
    assert failed['tokens'] == {'input': None, 'cached': None, 'output': None}
    assert (retry['model'], retry['task_id'], retry['rep']) == (
        failed['model'], failed['task_id'], failed['rep'])
    assert retry['outcome'] == 'ok'
    assert all(r['duration_ms'] == 25 and r['time_to_first_token_ms'] is None for r in records)
    assert result['telemetry']['codex']['dispatch_failures'] == 1


def test_unavailable_prices_partial_usage_and_provider_cache() -> None:
    call = {'model': 'claude-test', 'vendor': 'claude', 'purpose': 'judge',
            'status': 'unknown', 'usage_partial': True,
            'usage': {'input': 10, 'cache_read': 20, 'cache_write': 5, 'output': 2}}
    record = per_call_record(call, {})
    assert record['tokens'] == {'input': 10, 'cached': 20, 'output': 2}
    assert record['provider_usage'] == call['usage'] and record['usage_partial']
    assert record['api_equivalent_usd'] is None
    invalid = per_call_record({**call, 'usage': {'input': -1, 'output': 2}}, {})
    assert invalid['provider_usage'] is None


@pytest.mark.parametrize(('purpose', 'expected_role'), [('answer', 'answer'), ('judge', 'judge')])
def test_per_call_record_maps_supported_purpose(purpose: str, expected_role: str) -> None:
    call = {'model': 'claude-test', 'vendor': 'claude', 'purpose': purpose}
    assert per_call_record(call, {})['role'] == expected_role


def test_per_call_record_rejects_unsupported_purpose() -> None:
    call = {'model': 'claude-test', 'vendor': 'claude', 'purpose': 'gauntlet'}
    with pytest.raises(ValueError, match='unsupported call purpose'):
        per_call_record(call, {})
