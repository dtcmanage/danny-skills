"""Whole-answer private grading regressions exercised through grader-runner.py."""
from __future__ import annotations

import json
from pathlib import Path
import subprocess
import sys

import pytest

BENCH = Path(__file__).resolve().parents[1] / 'bench'


def verdict(tmp_path: Path, expected: str, candidate: str, kind: str = 'exact') -> str:
    task = tmp_path / 'bench-private-bank' / 'normalization'
    (task / 'golden').mkdir(parents=True)
    (task / 'task.json').write_text(json.dumps({'grader': kind}), encoding='utf-8')
    (task / 'golden' / ('answer.json' if kind == 'numeric' else 'answer.txt')).write_text(expected, encoding='utf-8')
    answer = tmp_path / 'candidate.txt'
    answer.write_text(candidate, encoding='utf-8')
    result = subprocess.run([sys.executable, str(BENCH / 'grader-runner.py'), str(task), str(answer)],
                            capture_output=True, text=True, timeout=10)
    assert result.returncode == 0, result.stderr
    return json.loads(result.stdout)['status']


@pytest.mark.parametrize('expected,candidate', [
    ('Yes', '  yES.\n'), ('E no', '**E no**'), ('yes', '__YES.__'),
    ('None', r'\(\boxed{None}\)'), ('Yes', r'\[\boxed{YES}\].'),
    ('yes', '***Yes***.'), ('yes', '*Yes*'), ('yes', '_yes_'),
    (r'$18\pi$', r'\[18\pi\]'),
    ('{2, 2, 4, 2, 6, 4, 8, 4, 10, 6}',
     r'\(\boxed{\left\{2,2,4,2,6,4,8,4,10,6\right\}}\)'),
    ('{2, 2, 4}', r'\[\{2, 2, 4\}\]'),
    ('1050625 + 10^{15}', '1000000001050625'),
    ('1050625 + 10^{15}', r'\boxed{10^15+1050625}'),
    ('1.776 * 10^-3 ', '0.001776'), ('1.776 * 10^-3 ', '1.776e-3'),
    ('1000000001050625', '1.000000001050625e15'),
    ('-100', '-1e2'), ('1e-100', '10^{-100}'),
    ('Yes', 'Yes!'), ('No', 'No?'), ('not stated', '**Not stated!**'),
    ('E no', 'E no?'), ('Yes', 'Yes.'), ('5', '5.'),
])
def test_exact_matches(tmp_path: Path, expected: str, candidate: str):
    assert verdict(tmp_path, expected, candidate) == 'pass'


@pytest.mark.parametrize('expected,candidate', [
    ('Yes', 'No'), ('Yes', 'Yesterday'), ('Yes', 'The answer is Yes.'),
    ('Yes', 'Because it follows.\nYes'), ('Yes', 'Yes or No'),
    ('Yes', '**Yes** **No**'), ('Yes', r'\boxed{Yes}\boxed{No}'),
    ('Yes', '$Yes$ $No$'), ('Yes', 'Yes..'),
    ('4', '4!'), ('4!', '4'), ('4!', '4.'), ('4', '4,'),
    ('4', '<4'), ('4', '4='), ('4', '+/-4'), ('4', '-4'),
    ('0.5', '5'), ('1.2', '12'), ('12', '1 2'),
    ('1000000001050625', '1000000001050624'),
    ('1000000001050625', '1.000000001050624e15'),
    ('1050625 + 10^{15}', '1050626+10^15'),
    ('4', '__import__("os").system("echo 4")'), ('4', '2**2'),
    ('4', '2^2^1'), ('4', '10^999999999'), ('4', 'NaN'),
    ('4', 'Infinity'), ('4', '4\nExplanation'), ('4', '4; 5'),
    ('{2, 2, 4}', '{2, 4}'), ('{2, 2, 4}', r'\{4, 2, 2\}'),
    ('{2, 2, 4}', '2, 2, 4'), ('{2, 2, 4}', '{2, 2, 4,}'),
    ('Bb3 1, Db4 1, F4 2', 'Db4 1, Bb3 1, F4 2'),
    ('E no', 'E  no'), ('x<4', 'x>4'), ('x=-4', 'x=4'),
    ('5', '5!'), ('5!', '5'), ('x', 'x!'), ('5', '5?'),
    ('Yes', 'Yes!!'), ('Yes', 'Yes!?'), ('Yes', 'Yes!.'),
    ('Yes', 'Yes,'), ('Yes', 'Yes;'), ('Yes', 'Yes:'),
    ('12', r'\(1\,2\)'), ('12', r'\(1\quad 2\)'),
    ('{2, 2, 4}', r'\{2,\,2,\,4\}'),
    ('{2, 2, 4}', r'\(\{2,\,2,\,4\}'),
    ('{2, 2, 4}', r'\(\{2,\,2,\,4\}\) or another set'),
])
def test_exact_wrong_answers(tmp_path: Path, expected: str, candidate: str):
    assert verdict(tmp_path, expected, candidate) == 'fail'


RETAINED_SET = '{2, 2, 4, 2, 6, 4, 8, 4, 10, 6}'


@pytest.mark.parametrize('spacing', [r'\,', r'\!', r'\;', r'\:', r'\quad ', r'\qquad '])
@pytest.mark.parametrize('wrapper', [r'\(%s\)', '\\[\n%s.\n\\]', '$%s$', '$$%s$$'])
@pytest.mark.parametrize('variant', ['correct', '3', '5', 'reordered', 'missing'])
def test_retained_latex_set(tmp_path: Path, spacing: str, wrapper: str, variant: str):
    elements = ['2', '2', '4', '2', '6', '4', '8', '4', '10', '6']
    if variant in ('3', '5'):
        elements[1] = variant
    elif variant == 'reordered':
        elements[1], elements[2] = elements[2], elements[1]
    elif variant == 'missing':
        elements.pop(1)
    candidate = wrapper % (r'\{' + (',' + spacing).join(elements) + r'\}')
    assert verdict(tmp_path, RETAINED_SET, candidate) == ('pass' if variant == 'correct' else 'fail')


@pytest.mark.parametrize('expected,candidate,passed', [
    ('{"answer":37.0}', '{"answer":3.7e1}', True),
    ('{"answer":1000000001050625}', '{"answer":1.000000001050625e15}', True),
    ('{"answer":1000000001050625}', '{"answer":1000000001050624}', False),
    ('{"answer":1000000001050625}', '{"answer":1.000000001050624e15}', False),
    ('{"answer":0.1}', '{"answer":0.10000000000000001}', False),
    ('{"answer":37}', '{"answer":"37"}', False),
    ('{"answer":1}', '{"answer":true}', False),
    ('{"answer":37}', '{"answer":37,"extra":0}', False),
    ('{"answer":37}', '{"answer":0,"answer":37}', False),
    ('{"answer":37}', '{"Answer":37}', False),
    ('{"answer":37}', '{"answer":NaN}', False),
    ('{"answer":37}', '{"answer":Infinity}', False),
    ('{"answer":37}', '{"answer":37} Explanation', False),
    ('{"answer":[1,2]}', '{"answer":[1e0,2.0]}', True),
    ('{"answer":[1,2]}', '{"answer":[2,1]}', False),
    ('{"answer":[1,2]}', '{"answer":[1,2,2]}', False),
    ('{"answer":37}', '{"answer":[37]}', False),
])
def test_numeric_json(tmp_path: Path, expected: str, candidate: str, passed: bool):
    assert verdict(tmp_path, expected, candidate, 'numeric') == ('pass' if passed else 'fail')
