"""Hand-computed fixtures for ranking, independent of vendor transports."""
import json
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'bench'))
from ranking import rank_category, rep_pass, overlap_ranks, picks, pareto_frontier, overall_view


def fixture(category='analysis', counts=(3, 2), public=None, tasks=1):
    contenders = [dict(model=m, effort=None, vendor=v) for m, v in [('a', 'x'), ('b', 'y')]]
    bank = [dict(task_id=str(t), task_version=1) for t in range(tasks)]
    calls, grades = [], []
    for c, passed in zip(contenders, counts):
        for t in bank:
            for rep in (1, 2, 3):
                key = dict(**c, **t, rep=rep)
                calls.append(dict(**key, role='answer', attempt=1, outcome='ok', tokens={'output': 10},
                                  api_equivalent_usd=2, duration_ms=100, time_to_first_token_ms=5))
                grades.append(dict(**key, grader_pass=rep <= passed))
    community = dict(dimension_framework='provisional', records=public or [])
    return contenders, bank, calls, grades, community


def rank(args, **kwargs):
    return rank_category('analysis', *args, seed=42, samples=200, **kwargs)


def test_pass_coverage_blend_and_judge_cost():
    assert rep_pass(dict(calibrated_scores=[.6, .8], rubric_threshold=.7)) is True
    assert rep_pass(dict(calibrated_scores=[.5, .7], rubric_threshold=.7)) is False
    assert rep_pass(dict(calibrated_scores=[1], rubric_threshold=.7)) is None
    args = fixture(public=[dict(model='a', effort=None, category='analysis', community_score=.5)])
    args[2].append(dict(args[2][0], role='judge', api_equivalent_usd=1000))
    result = rank(args)
    a, b = result['models']
    # a: 3/3 own, .6*1+.4*.5=.8; b: 2/3, no community fallback.
    assert a['quality'] == pytest.approx(.8)
    assert b['quality'] == pytest.approx(2/3)
    assert a['coverage'] == 1 and a['unknown'] == 0
    assert a['suite_cost_usd'] == 6 and a['usd_per_passed'] == 2
    assert a['answer_tokens_per_passed'] == 10
    assert a['median_duration_ms'] == 100 and a['median_ttft_ms'] == 5
    json.dumps(result, allow_nan=False)


def test_unknown_retry_and_eligibility():
    args = fixture(tasks=4)
    # 10/12 = 83.33%, below 90%; dispatch failure is unknown, never failed.
    args[2][0]['outcome'] = 'unknown'
    args[3].pop(1)
    args[2].append(dict(args[2][2], attempt=2))
    a = rank(args)['models'][0]
    assert a['completed'] == 10 and a['unknown'] == 2 and not a['eligible']
    assert a['dispatch_failures'] == 1 and a['retries'] == 1
    assert rank(args)['first']['model'] == 'b'


def row(model, quality=1, cost=2, speed=100, rank=1, vendor='x'):
    return dict(model=model, effort=None, vendor=vendor, quality=quality,
                usd_per_passed=cost, median_duration_ms=speed, eligible=True, quality_rank=rank)


def test_overlap_and_pareto():
    rows = [dict(quality_interval=b) for b in [[.8, 1], [.7, .9], [.1, .2]]]
    overlap_ranks(rows)
    # First two overlap: neither lower exceeds other's upper. Both beat third.
    assert [r['quality_rank'] for r in rows] == [1, 1, 3]
    a, b, c = row('a', 1, 2), row('b', .5, 3), row('c', .5, 1)
    assert pareto_frontier([a, b, c]) == [a, c]


def test_formula_zero_range_holder_protected_and_backup():
    a, b = row('a', 1, 4, 200), row('b', .5, 2, 100, vendor='y')
    selection = picks([a, b], 'analysis')
    # a normalized (1,0,0) -> .60; b (0,1,1) -> .40.
    assert a['default_score'] == .6 and b['default_score'] == .4
    assert selection['first']['model'] == 'a' and selection['second']['model'] == 'b'
    assert not selection['second_below_top_quality_rank']
    assert picks([a, b], 'complex-coding')['first']['model'] == 'b'
    b['quality_rank'] = 2
    assert picks([a, b], 'analysis')['second_below_top_quality_rank']
    same = [row('a'), row('b', vendor='y')]
    assert picks(same, 'analysis', ('b', None))['first']['model'] == 'b'
    assert all(r['default_score'] == 1 for r in same)  # all three ranges zero
    same[0]['eligible'] = False
    assert picks(same, 'analysis')['first']['model'] == 'b'
    assert picks([row('a')], 'analysis')['second'] is None


def test_bootstrap_determinism_fixed_community_and_pair_intersection():
    args = fixture(counts=(3, 0), tasks=2, public=[
        dict(model='a', effort=None, category='analysis', community_score=.25)])
    first = rank(args)
    assert first == rank(args)
    # Every a sample is 1, fixed public .25: .6 + .1 = .7 exactly.
    assert first['models'][0]['quality_interval'] == pytest.approx([.7, .7])
    assert first['paired_comparisons'][0]['difference_interval'] == pytest.approx([.7, .7])
    args[3][:] = [g for g in args[3] if not (g['model'] == 'b' and g['task_id'] == '1')]
    assert rank(args)['paired_comparisons'][0]['shared_tasks'] == [['0', 1]]
    assert first['models'][1]['zero_passes'] and first['models'][1]['usd_per_passed'] is None


def test_overall_shared_and_unavailable():
    args = fixture()
    one = rank(args)
    other = dict(category='math', models=[row('a', .5, 4, 200), row('b', 1, 2, 100)])
    overall = overall_view([one, other], args[0])
    # a: normalized quality 1 then 0 -> .5; costs 1 then 0 -> .5;
    # speeds equal in analysis (1), math worst (0) -> .5; total .5.
    assert overall['models'][0]['score'] == pytest.approx(.5)
    assert overall['categories'] == ['analysis', 'math']
    assert not overall_view([dict(category='empty', models=[])], args[0])['available']


def test_ninety_percent_boundary_and_empty_evidence():
    args = fixture(tasks=10)
    # 27 / (10*3) = .90 qualifies; 26/30 does not.
    args[3][:] = [g for g in args[3] if not (g['model'] == 'a' and g['task_id'] == '0')]
    assert rank(args)['models'][0]['eligible']
    args[3].pop(0)
    assert not rank(args)['models'][0]['eligible']
    empty = rank((args[0], args[1], [], [], args[4]))
    assert empty['first'] is None and empty['second'] is None
    assert all(r['quality'] is None and r['unknown'] == 30 for r in empty['models'])
