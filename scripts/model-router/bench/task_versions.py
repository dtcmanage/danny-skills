"""Content versions, freshness gaps and exact-version scoring gates for the bank.

The index is the raw bank identity used by golden review. Consumers must call
require_same_index before comparing scores and scoreable_tasks before dispatch.
"""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
from typing import Any, Mapping


STRONG_COMMUNITY = {'routine-coding', 'complex-coding', 'ui-frontend', 'code-review', 'math'}
DEFAULT_ROSTER = Path(__file__).resolve().parents[3] / 'references/model-router/default-roster.json'


def task_version(task: Path, files: list[Path] | None = None) -> str:
    """Hash all relative names and bytes, using the review bank's cache exclusions."""
    if files is None:
        from review import bank_files
        files = bank_files(task)

    digest = hashlib.sha256()
    for path in files:
        name, data = path.relative_to(task).as_posix().encode(), path.read_bytes()
        digest.update(len(name).to_bytes(8, 'big') + name)
        digest.update(len(data).to_bytes(8, 'big') + data)
    return digest.hexdigest()


def build_index(tasks: Path, private: Path | None = None) -> dict[str, Any]:
    from review import bank_hash, task_folders

    folders = task_folders(tasks, private)
    return {'schema_version': 1, 'dimension_framework': 'provisional',
            'index_version': bank_hash(tasks, private),
            'tasks': {name: task_version(folder) for name, (folder, _) in folders.items()}}


def changed_tasks(previous: Mapping[str, Any], current: Mapping[str, Any]) -> list[str]:
    """Include additions, edits and retirements; only surviving tasks can rerun."""
    before, after = previous['tasks'], current['tasks']
    return sorted(name for name in before.keys() | after.keys() if before.get(name) != after.get(name))


def tasks_to_rerun(previous: Mapping[str, Any], current: Mapping[str, Any]) -> list[str]:
    return [name for name in changed_tasks(previous, current) if name in current['tasks']]


def require_same_index(left: Mapping[str, Any], right: Mapping[str, Any]) -> None:
    """Refuse cross-index comparison, including legacy scores with no identity."""
    if not left.get('index_version') or left['index_version'] != right.get('index_version'):
        raise ValueError('Scores from different or missing index versions cannot be compared')


def is_draft(metadata: Mapping[str, Any]) -> bool:
    return (str(metadata.get('status', '')).upper() == 'DRAFT'
            or metadata.get('draft') is True or metadata.get('grader') == 'draft')


def is_scoreable(task: Path, approval: Mapping[str, Any], task_id: str | None = None) -> bool:
    """Only an explicit golden-review choice for these exact bytes permits scoring.

    DRAFTs must first be promoted by editing their metadata, then reviewed again.
    Never trust an aggregate approved flag or an approval for an earlier version.
    """
    metadata = json.loads((task / 'task.json').read_text(encoding='utf-8'))
    name = task_id or task.name
    choices, approved_versions = approval.get('tasks', {}), approval.get('task_versions', {})
    if not isinstance(choices, dict) or not isinstance(approved_versions, dict):
        return False
    return (not is_draft(metadata)
            and (metadata.get('source') != 'session-log' or any((task / 'golden').glob('*')))
            and choices.get(name) == 'approved'
            and approved_versions.get(name) == task_version(task))


def scoreable_tasks(tasks: Path, approval: Mapping[str, Any],
                    private: Path | None = None) -> list[str]:
    from review import task_folders

    index = build_index(tasks, private)
    if approval.get('index_version') != index['index_version']:
        return []
    return [name for name, (folder, _) in task_folders(tasks, private).items()
            if is_scoreable(folder, approval, name)]


def category_gaps(tasks: Path, roster: Mapping[str, Any],
                  private: Path | None = None) -> dict[str, dict[str, int]]:
    from review import task_folders

    counts = {category: 0 for category in roster['category_jobs'] if category != 'image-generation'}
    for folder, _ in task_folders(tasks, private).values():
        metadata = json.loads((folder / 'task.json').read_text(encoding='utf-8'))
        category = metadata.get('category')
        if category in counts and not is_draft(metadata):
            counts[category] += 1
    return {category: {'target': 5 if category in STRONG_COMMUNITY else 8, 'count': count,
                       'gap': max(0, (5 if category in STRONG_COMMUNITY else 8) - count)}
            for category, count in counts.items()}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--tasks', type=Path, required=True)
    parser.add_argument('--private', type=Path)
    parser.add_argument('--roster', type=Path, default=DEFAULT_ROSTER)
    parser.add_argument('--previous', type=Path, help='previous index JSON; reports changed tasks to rerun')
    args = parser.parse_args()
    index = build_index(args.tasks, args.private)
    index['category_gaps'] = category_gaps(args.tasks, json.loads(args.roster.read_text()), args.private)
    if args.previous:
        previous = json.loads(args.previous.read_text())
        index['changed_tasks'] = changed_tasks(previous, index)
        index['tasks_to_rerun'] = tasks_to_rerun(previous, index)
    print(json.dumps(index, indent=2))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
