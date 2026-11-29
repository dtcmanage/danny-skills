"""Parse captured production calls with the sibling CC app; never call its CLI main.

This is a required integration dependency, not a skip: the full ship gate must
detect CLI drift. Set DANNY_COMMAND_CENTER_APP for a checkout outside the normal
workspace layout. Missing source/dependencies fail with an actionable diagnostic.
"""

from contextlib import redirect_stderr
from io import StringIO
import json
import os
from pathlib import Path
import sys


def main(calls_path: Path) -> None:
    repo = Path(__file__).resolve().parents[3]
    app = Path(os.environ.get('DANNY_COMMAND_CENTER_APP',
        str(repo.parent.parent / 'Command Center' / 'command-center-app'))).resolve()
    if not (app / 'command_center' / 'cli.py').is_file():
        raise RuntimeError(f'Actual Command Center parser required at {app}; '
                           'set DANNY_COMMAND_CENTER_APP to its checkout (no mocked fallback).')
    sys.path.insert(0, str(app))
    from command_center.cli import _parser

    calls = [json.loads(line) for line in calls_path.read_text(encoding='utf-8-sig').splitlines()]
    adds = [call for call in calls if call[0] == 'add']
    assert adds, 'No production add calls captured'
    kinds = set()
    for argv in adds:
        fields = vars(_parser().parse_args(argv))
        assert fields['kind'] == 'needs-you' and fields['lane'] == 'you-then-ai'
        assert fields['workstation'] == 'Skill Creation'
        assert all(fields[name].strip() for name in ('context', 'next_action', 'starter_prompt'))
        kinds.add(fields['thread_key'].split('/')[1])
    assert kinds == {'tie', 'effort', 'roster', 'frontier'}, kinds
    closes = [call for call in calls if call[0] == 'done']
    assert closes, 'No production close calls captured'
    for argv in closes:
        fields = vars(_parser().parse_args(argv))
        assert fields['item_id'].startswith('id:')
        assert int(fields['item_id'][3:]) >= 1001
        assert fields['done_note'].strip()
    # Prove this real parser rejects the original broken argv.
    broken = list(adds[0])
    index = broken.index('--lane')
    del broken[index:index + 2]
    with redirect_stderr(StringIO()):
        try:
            _parser().parse_args(broken)
        except SystemExit as error:
            assert error.code == 2
        else:
            raise AssertionError('Actual CC parser unexpectedly accepted missing --lane')
    print(f'PASS: {len(adds)} exact production add calls parsed by {app / "command_center/cli.py"}')
    print(f'PASS: {len(closes)} exact production close calls use id:<permanent_id>')


if __name__ == '__main__':
    main(Path(sys.argv[1]))
