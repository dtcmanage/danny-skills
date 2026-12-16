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


def test_overall_zero_passes_and_missing_speed_still_count():
    args = fixture(counts=(3, 0))
    result = rank(args)
    a, b = result['models']
    assert b['usd_per_passed_rank'] == b['answer_tokens_per_passed_rank'] == 2
    assert not b['pareto'] and not b['cost_unknown']
    b['median_duration_ms'] = None
    overall = overall_view([result], args[0])
    assert overall['categories'] == ['analysis']
    # a gets (1,1,1); b gets (0,0,0), including absent cost/speed.
    assert [r['score'] for r in overall['models']] == [1, 0]


@pytest.mark.parametrize('eligible', [True, False])
def test_pick_normalization_ignores_low_rank_and_ineligible(eligible):
    a, b = row('a', .99, 10, 200), row('b', 1, 100, 100, vendor='y')
    c = row('c', 0, .001, 100, rank=3)
    c['eligible'] = eligible
    # Both top-rank models are on the quality/cost frontier: a is cheaper
    # but slower and slightly lower quality. Pool-only normalization gives
    # a=.6*0+.25*1+.15*0=.25; b=.6*1+.25*0+.15*1=.75.
    assert pareto_frontier([a, b]) == [a, b]
    assert picks([a, b], 'analysis')['first']['model'] == 'b'
    assert [a['default_score'], b['default_score']] == pytest.approx([.25, .75])
    # Whole-category normalization would give a=.6*.99+
    # .25*(100-10)/(100-.001)=.81900225..., beating b=.6+.15=.75.
    # Neither rank-3 eligibility setting may change the top-rank scores.
    assert picks([a, b, c], 'analysis')['first']['model'] == 'b'
    assert [a['default_score'], b['default_score']] == pytest.approx([.25, .75])
    assert picks([a, b, c], 'analysis')['second']['model'] == 'a'


def test_holder_keeps_mathematically_equal_float_scores():
    # Quality spans 0..1, cost/speed span 0..1 (inverted).
    # a=3/5+(3/20)*(3/4)=57/80=.7125;
    # b=(3/5)*(25/48)+1/4+3/20=57/80 too.
    rows = [row('a', 1, 1, 1/4), row('b', 25/48, 0, 0),
            row('c', 0, .5, 1)]
    assert picks(rows, 'analysis', ('a', None))['first']['model'] == 'a'
    # Raw floats favor b (.7125) over a (.7124999999999999), so this
    # fixture exercises holder retention only after score rounding.
    assert rows[0]['default_score'] < rows[1]['default_score']
    assert [r['default_score'] for r in rows[:2]] == pytest.approx([.7125, .7125])


def test_model_interval_uses_own_tasks_while_pairs_use_intersection():
    args = fixture(counts=(0, 0), tasks=3, public=[
        dict(model='a', effort=None, category='analysis', community_score=.25)])
    for g in args[3]:
        if g['model'] == 'a' and g['task_id'] == '2':
            g['grader_pass'] = True
    args[3][:] = [g for g in args[3] if g['model'] == 'a' or g['task_id'] == '0']
    result = rank(args)
    a = result['models'][0]
    # Own=3/9; quality=.6/3+.4*.25=.3. Task resampling spans
    # all-fail and all-pass samples; fixed community maps bounds to [.1,.7].
    assert a['quality'] == pytest.approx(.3)
    assert a['quality_interval'] == pytest.approx([.1, .7])
    pair = result['paired_comparisons'][0]
    assert pair['shared_tasks'] == [['0', 1]]
    assert pair['difference_interval'] == pytest.approx([.1, .1])


def test_unknown_price_is_explicit_and_ranks_last():
    args = fixture()
    args[2][0]['api_equivalent_usd'] = None
    a, b = rank(args)['models']
    assert a['cost_unknown'] and not a['zero_passes']
    assert a['usd_per_passed'] is None and a['usd_per_passed_rank'] == 2
    assert not b['cost_unknown']


def test_completed_speed_final_attempt_and_all_attempt_costs():
    args = fixture()
    args[2][0].update(outcome='error', duration_ms=900, api_equivalent_usd=7)
    args[2].append(dict(args[2][0], attempt=2, outcome='ok', duration_ms=300,
                        api_equivalent_usd=3))
    args[2][1]['duration_ms'] = 200
    a = rank(args)['models'][0]
    # Successful durations [300,200,100] -> 200; all answer costs
    # [7,2,2,3] -> 14, including the failed first attempt.
    assert a['median_duration_ms'] == 200
    assert a['suite_cost_usd'] == 14 and a['usd_per_passed'] == pytest.approx(14/3)
    assert a['dispatch_failures'] == a['retries'] == 1


def test_protected_speed_holder_and_score_tie_cost():
    a, b = row('a', cost=2, speed=200), row('b', cost=2, speed=100)
    assert picks([a, b], 'code-review', ('a', None))['first']['model'] == 'b'
    a['median_duration_ms'] = 100
    assert picks([a, b], 'code-review', ('b', None))['first']['model'] == 'b'
    rows = [row('a', 1, 1, 1/3), row('b', .5, 0, 0), row('c', 0, .5, 1)]
    # Equal .7 scores, no holder: b has the lower cost.
    assert picks(rows, 'analysis')['first']['model'] == 'b'


@pytest.mark.parametrize('single_judge', [False, True])
def test_gauntlet_grade_adapter(single_judge):
    from ranking import gauntlet_grades, rep_pass
    call = dict(answer_id='answer', role='answer', outcome='ok', model='m', effort='low',
                task_id='t', task_version='hash', rep=1)
    report = dict(calls=[call], outcomes=[dict(answer_id='answer', grade=dict(status='ok', passed=True, single_judge=single_judge))])
    rows = gauntlet_grades(report)
    assert rows == [dict(model='m', effort='low', task_id='t', task_version='hash', rep=1,
                         grader_pass=True, single_judge=single_judge)]
    assert rep_pass(rows[0]) is True
    report['outcomes'][0]['probe'] = True
    assert gauntlet_grades(report) == []
