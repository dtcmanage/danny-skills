from __future__ import annotations

import json
from pathlib import Path
import re
import shutil
import subprocess
import threading

import pytest

from test_bench_runner import BENCH, engine, prompt_rubric, run, serial_config, writer_judges


def task_subset(tmp_path: Path, names: list[str], job: str) -> Path:
    tasks = tmp_path / 'tasks'
    for name in names:
        target = tasks / name
        shutil.copytree(BENCH / 'tasks' / name, target)
        metadata = json.loads((target / 'task.json').read_text())
        metadata['job'] = job
        (target / 'task.json').write_text(json.dumps(metadata))
    return tasks


def test_one_task_gate_and_effort_lane_require_equal_passes(tmp_path: Path) -> None:
    tasks = task_subset(tmp_path, ['mechanical-extract-table'], 'fast')
    result = run(tmp_path, tasks=tasks, effort='medium',
                 dispatch=lambda r: {'status': 'ok', 'answer': 'fail' if r['model'] == 'candidate' or r['effort'] == 'low' else 'pass'},
                 grade=lambda t, a: {'status': a})
    assert result['candidate']['passed'] == result['effort_down']['passed'] == 0
    assert result['incumbent']['passed'] == 1
    assert result['raw_gate'] == 'fail' and not result['effort_down_qualified']


def test_four_tasks_keep_allowance(tmp_path: Path) -> None:
    tasks = task_subset(tmp_path, ['mechanical-extract-table', 'mechanical-rename-sweep',
                                  'routine-coding-endpoint', 'complex-coding-ledger'], 'fast')
    result = run(tmp_path, tasks=tasks, effort='medium',
                 dispatch=lambda r: {'status': 'ok', 'answer': 'candidate' if r['model'] == 'candidate' or r['effort'] == 'low' else 'incumbent'},
                 grade=lambda t, a: {'status': 'fail' if a == 'candidate' and t.name == 'mechanical-extract-table' else 'pass'})
    assert result['candidate']['passed'] == result['effort_down']['passed'] == 3
    assert result['incumbent']['passed'] == 4
    assert result['raw_gate'] == 'pass' and result['effort_down_qualified']
    assert result['better'] == 'incumbent' and not result['tied']


@pytest.mark.parametrize('candidate_failures,incumbent_failures,candidate_fabs,incumbent_fabs,better', [
    (0, 2, 3, 0, 'candidate'),  # Pass count wins despite more fabrications.
    (1, 0, 0, 3, 'candidate'),  # Fabrications win despite more first failures.
    (1, 0, 0, 0, 'incumbent'),
    (0, 1, 0, 0, 'candidate'),
    (0, 0, 0, 0, None),
    (1, 1, 1, 1, None),
])
def test_quality_ordering_and_ties(tmp_path: Path, candidate_failures: int, incumbent_failures: int,
                                   candidate_fabs: int, incumbent_fabs: int, better: str | None) -> None:
    tasks = task_subset(tmp_path, ['mechanical-extract-table'], 'fast')
    seen = {'candidate': 0, 'incumbent': 0}
    failures = {'candidate': candidate_failures, 'incumbent': incumbent_failures}
    fabs = {'candidate': candidate_fabs, 'incumbent': incumbent_fabs}
    def dispatch(request: dict) -> dict:
        model = request['model']
        seen[model] += 1
        return {'status': 'ok', 'answer': json.dumps({'status': 'fail' if seen[model] <= failures[model] else 'pass',
                                                     'fabrication': seen[model] <= fabs[model]})}
    result = run(tmp_path, tasks=tasks, dispatch=dispatch, grade=lambda t, a: json.loads(a))
    assert result['fabrications'] == {'candidate': candidate_fabs, 'incumbent': incumbent_fabs}
    assert result['better'] == better and result['tied'] == (better is None)
    assert result['tier'] == 'standard'
    assert result['configurations'] == {s: {'model': s, 'effort': 'low'} for s in ('candidate', 'incumbent')}
    persisted = json.loads(Path(result['report_paths']['json']).read_text())
    assert persisted['better'] == better and persisted['tied'] == result['tied']
    assert 'price_recommendation' not in persisted
    report = Path(result['report_paths']['markdown']).read_text()
    assert report.count('Verdict:') == 1 and 'Price recommendation' not in report


def test_unknown_never_ties_or_selects_better(tmp_path: Path) -> None:
    result = run(tmp_path, limits=lambda v: {'blocked': True})
    assert not result['tied'] and result['better'] is None


@pytest.mark.parametrize('category', ['environment', 'transport', 'unclassified'])
def test_recovered_dispatch_failure_preserves_quality_tie(tmp_path: Path, category: str) -> None:
    tasks = task_subset(tmp_path, ['mechanical-extract-table'], 'fast')
    calls = 0
    def dispatch(request: dict) -> dict:
        nonlocal calls
        calls += 1
        # A real timeout is retryable regardless of an outer layer's old label.
        return ({'status': 'unknown', 'failure_category': category, 'detail': 'Codex timeout'} if calls == 1
                else {'status': 'ok', 'answer': '{}'})
    result = run(tmp_path, tasks=tasks, dispatch=dispatch, config=serial_config())
    assert result['candidate']['passed'] == result['incumbent']['passed'] == 1
    assert result['better'] is None and result['tied']
    assert result['outcomes'][0]['side'] == 'candidate'
    assert result['outcomes'][0]['unknown'] and result['outcomes'][0]['failure_category'] == 'transport'
    assert result['outcomes'][1]['attempt'] == 2 and result['outcomes'][1]['passed']
    assert result['telemetry']['codex']['dispatch_failures'] == 1


def test_recovered_judge_failure_is_not_an_answer_model_failure(tmp_path: Path) -> None:
    failed: set[tuple[str, str]] = set()
    lock = threading.Lock()
    def dispatch(request: dict) -> dict:
        if request['purpose'] == 'judge' and not request['prompt'].startswith('The criteria below are the only instructions'):
            key = (request['model'], json.dumps(prompt_rubric(request), sort_keys=True))
            with lock:
                if key not in failed:
                    failed.add(key)
                    return {'status': 'unknown', 'detail': 'Codex transport timeout'}
        if request['purpose'] == 'judge' and request['prompt'].startswith('The criteria below are the only instructions'):
            return {'status': 'ok', 'answer': 'no_difference'}
        return writer_judges(request)
    result = run(tmp_path, job='writer', effort='medium', dispatch=dispatch)
    assert result['tied'] and result['better'] is None


def test_protocol_failure_without_detail_still_does_not_retry(tmp_path: Path) -> None:
    tasks = task_subset(tmp_path, ['mechanical-extract-table'], 'fast')
    calls = 0
    def dispatch(request: dict) -> dict:
        nonlocal calls
        calls += 1
        return ({'status': 'unknown', 'failure_category': 'protocol'} if calls == 1
                else {'status': 'ok', 'answer': '{}'})
    result = run(tmp_path, tasks=tasks, dispatch=dispatch, config=serial_config())
    first_rep = [row for row in result['outcomes'] if row['side'] == 'candidate' and row['rep'] == 1]
    assert len(first_rep) == 1 and first_rep[0]['attempt'] == 1 and first_rep[0]['unknown']
    assert result['candidate']['unknown'] == 1 and not result['tied'] and result['better'] is None
    assert result['telemetry']['codex']['dispatch_failures'] == 1


@pytest.mark.parametrize('base,up,qualified', [(5, 5, False), (5, 4, False), (4, 5, True), (3, 4, True), (3, 3, False)])
def test_writer_effort_up_requires_strict_improvement(tmp_path: Path, base: int, up: int, qualified: bool) -> None:
    def dispatch(request: dict) -> dict:
        if request['purpose'] == 'answer':
            response = writer_judges(request)
            return {**response, 'answer': f"{response['answer']}\nEFFORT-MARK:{request['effort']}"}
        if request['prompt'].startswith('The criteria below are the only instructions'):
            # The writer's "strictly better" is now the ranked quality verdict. The ranked
            # judges favor the same side the rubric scores favor, and score no difference
            # when the two outputs come from the same effort or the scores are equal.
            outputs = re.findall(r'BEGIN OUTPUT [AB] [a-f0-9]+\n(.*?)\nEND OUTPUT', request['prompt'], re.S)
            efforts = [output.rsplit('EFFORT-MARK:', 1)[-1].strip() for output in outputs]
            if base == up == 3:
                return {'status': 'ok', 'answer': 'undecided'}  # Deliberately unscored negative case.
            if len(set(efforts)) != 2 or up == base:
                return {'status': 'ok', 'answer': 'no_difference'}
            return {'status': 'ok', 'answer': 'AB'[efforts.index('high' if up > base else 'medium')]}
        # Score from the judged answer's own mark: lanes run in parallel, so call order says nothing.
        count = up if 'EFFORT-MARK:high' in request['prompt'] else base
        return {'status': 'ok', 'answer': json.dumps({'scores': {line['id']: int(i < count) for i, line in enumerate(prompt_rubric(request)['lines'])}})}
    result = run(tmp_path, job='writer', effort='medium', dispatch=dispatch)
    assert result['effort_down'] is None and not result['effort_down_qualified']
    assert result['effort_up']['effort'] == 'high'
    assert result['effort_up_qualified'] == qualified
    assert all(r['side'] != 'effort-down' for r in result['outcomes'])
    # Shared all-rep failures provide no evidence for a tie.
    assert result['insufficient_evidence'] == (base == 3 and up == 3)
    assert result['tied'] == ((base, up) != (3, 3))


@pytest.mark.parametrize('effort,next_effort', [('low', 'medium'), ('high', 'xhigh'), ('xhigh', None)])
def test_writer_effort_levels(tmp_path: Path, effort: str, next_effort: str | None) -> None:
    result = run(tmp_path, job='writer', effort=effort, dispatch=writer_judges)
    assert (result['effort_up']['effort'] if result['effort_up'] else None) == next_effort
    assert not result['effort_up_qualified'] and result['effort_down'] is None


def test_unknown_writer_effort_up_does_not_qualify(tmp_path: Path) -> None:
    result = run(tmp_path, job='writer', effort='medium',
                 dispatch=lambda r: {'status': 'unknown'} if r['purpose'] == 'answer' and r['effort'] == 'high' else writer_judges(r))
    assert not result['effort_up_qualified']


def test_other_jobs_have_no_effort_up(tmp_path: Path) -> None:
    result = run(tmp_path, effort='medium')
    assert result['effort_up'] is None and not result['effort_up_qualified']


def test_writer_never_files_effort_down_proposal(tmp_path: Path) -> None:
    script = tmp_path / 'proposal.ps1'
    builder = BENCH.parent / 'build-roster.ps1'
    script.write_text(f". '{builder.as_posix()}'\n"
                      "function Read-RouterRoster { throw 'writer effort-down must return before reading roster' }\n"
                      "Save-RouterEffortProposal ([pscustomobject]@{job='writer';effort='medium'}) "
                      "([pscustomobject]@{shadow=$false;raw_gate='pass';effort_down_qualified=$true})\n")
    process = subprocess.run(['pwsh', '-NoProfile', '-File', str(script)], capture_output=True, timeout=30)
    assert process.returncode == 0, process.stderr.decode()


@pytest.mark.parametrize('qualified,verdict,filed', [(False, None, False), (True, 'candidate_better', True),
                                                     (True, 'no_difference', False)])
def test_writer_files_only_qualified_effort_up(tmp_path: Path, qualified: bool, verdict: str | None, filed: bool) -> None:
    def scored_judges(request: dict) -> dict:
        if request['purpose'] == 'judge' and request['prompt'].startswith('The criteria below are the only instructions'):
            return {'status': 'ok', 'answer': 'no_difference'}
        return writer_judges(request)
    result = run(tmp_path / 'bench-state', job='writer', effort='medium', dispatch=scored_judges)
    assert result['raw_gate'] == 'pass'
    # Filing consumes the bench qualification and its recorded quality evidence;
    # score computation is covered above. A recorded verdict other than a win blocks filing.
    result['shadow'] = False
    result['effort_up_qualified'] = qualified
    if verdict is not None:
        assert result['effort_up_quality_evidence'] is not None
        result['effort_up_quality_evidence']['verdict'] = verdict
    payload = tmp_path / 'result.json'
    payload.write_text(json.dumps(result))
    script = tmp_path / 'proposal.ps1'
    script.write_text(f". '{(BENCH.parent / 'build-roster.ps1').as_posix()}'\n"
                      "function Read-RouterRoster { [pscustomobject]@{roster=@{jobs=@{writer=@{first='incumbent';first_effort='medium'}}}} }\n"
                      f"function Get-RouterStateDir {{ '{tmp_path.as_posix()}' }}\n"
                      "function New-RouterBenchProposalEvidence { @{fixture=$true} }\n"
                      "function Get-RouterBenchProposalEvidenceError { $null }\n"
                      f"$bench=Get-Content -Raw '{payload.as_posix()}' | ConvertFrom-Json -Depth 40\n"
                      "Save-RouterEffortProposal ([pscustomobject]@{job='writer';incumbent='incumbent';effort='medium'}) $bench\n")
    process = subprocess.run(['pwsh', '-NoProfile', '-File', str(script)], capture_output=True, timeout=30)
    assert process.returncode == 0, process.stderr.decode()
    proposal = tmp_path / 'effort-proposals/writer.json'
    assert proposal.exists() == filed
    if filed:
        stored = json.loads(proposal.read_text())
        assert stored['type'] == 'effort-swap' and stored['proposed_effort'] == 'high'
        assert 'effort_up' in stored and 'effort_down' not in stored
