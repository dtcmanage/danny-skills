"""Mine caller-supplied Claude/Codex transcripts into sanitized DRAFT task shapes.

No model calls, scoring or approvals. Excerpts are untrusted data, never commands.
Only user messages are considered; tool output and assistant text are discarded.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
from typing import Any, Iterator, Mapping

from task_versions import DEFAULT_ROSTER


# No Python redaction helper exists in the repository. Deliberately conservative:
# losing source detail is preferable to persisting a credential or local locator.
def scrub(text: str) -> str:
    """Redact configured names (one literal name per line); no ambiguous title-case guessing."""
    names_file = os.environ.get('BENCH_REDACT_NAMES_FILE')
    if names_file:
        names = Path(names_file).read_text(encoding='utf-8').splitlines()
        for name in sorted((n.strip() for n in names if n.strip()), key=len, reverse=True):
            text = re.sub(r'(?<!\w)' + re.escape(name) + r'(?!\w)',
                          '[REDACTED-NAME]', text, flags=re.I)
    text = re.sub(r'-----BEGIN [^-]*PRIVATE KEY-----.*?-----END [^-]*PRIVATE KEY-----',
                  '[REDACTED-SECRET]', text, flags=re.S)
    text = re.sub(r'''(?im)^.*(?:password|passwd|secret|api[_ -]?key|token|authorization|credential|sig|key)[\w -]*["']?\s*[=:].*$''',
                  '[REDACTED-SECRET]', text)
    text = re.sub(r'(?i)\bBearer\s+\S+|\b(?:sk-|gh[pousr]_|github_pat_|pat_|xox[baprs]-)[\w-]+|\bAKIA[A-Z0-9]{16}\b|\beyJ[\w-]+\.[\w-]+\.[\w-]+',
                  '[REDACTED-SECRET]', text)
    text = re.sub(r'[\w.+%-]+@[\w.-]+\.[A-Za-z]{2,}', '[REDACTED-EMAIL]', text)
    text = re.sub(r'https?://\S+', '[REDACTED-URL]', text)
    text = re.sub(r'''["'](?:[A-Za-z]:[\\/]|/|~/|\.\.?/)[^"'\n]*["']''', '[REDACTED-PATH]', text)
    text = re.sub(r'(?<!\w)(?:[A-Za-z]:[\\/]|\\\\|/|~/|\.\.?/)[^\n,;<>]*', '[REDACTED-PATH]', text)
    # Relative filenames, account numbers and long opaque tokens are also unsafe
    # source details. Preserve the request shape instead.
    text = re.sub(r'\b[\w.-]+(?:[/\\][\w.-]+)+\b|\b[\w-]+\.(?:py|js|ts|json|md|csv|pdf|txt)\b', '[REDACTED-PATH]', text)
    text = re.sub(r'\b[A-Za-z]*\d{6,}\b|\b[A-Za-z0-9_+/=-]{24,}\b', '[REDACTED-SECRET]', text)
    return text.strip()


def user_messages(record: Mapping[str, Any]) -> Iterator[tuple[str, str | None]]:
    """Support Claude message records and Codex response_item/event_msg records."""
    message = record.get('message', record.get('payload', record))
    if not isinstance(message, dict):
        return
    kind = record.get('type')
    user = (message.get('role') == 'user' or kind == 'user'
            or (kind == 'event_msg' and message.get('type') == 'user_message'))
    if not user:
        return
    content = message.get('content', message.get('message', ''))
    if isinstance(content, str):
        yield content, record.get('category')
    elif isinstance(content, list):
        chunks = [part.get('text', '') for part in content if isinstance(part, dict)
                  and part.get('type') in {'text', 'input_text'} and isinstance(part.get('text'), str)]
        if chunks:
            yield '\n'.join(chunks), record.get('category')


CATEGORY_CUES = (
    ('code-review', r'code review|review.*(?:code|diff|pull request)'),
    ('complex-coding', r'migration|architecture|refactor|ledger'),
    ('ui-frontend', r'frontend|\bUI\b|layout|component'),
    ('routine-coding', r'\bcode\b|\bbug\b|python|endpoint|unit test'),
    ('math', r'\bmath\b|equation|calculate|probability'),
    ('classification-escalation', r'classif|triage|escalat'),
    ('long-form-writing', r'investor letter|\bwrite\b|\bdraft\b|voice|long.form'),
    ('deep-research', r'research|diligence|source.*compar'),
    ('planning', r'\bplan\b|roadmap|milestone'),
    ('analysis', r'\bDDQ\b|analy|fund|reconcil'),
    ('mechanical', r'extract|rename|format|convert'),
)


def mine_tasks(source: Path, output: Path, roster: Mapping[str, Any]) -> list[Path]:
    """One pass proposes at most two unique additions/replacements per category.

    The caller owns promotion and golden answers. Drafts deliberately lack those
    answers; source filenames/paths and transcript metadata are never persisted.
    """
    from review import TASKS

    source, output = source.resolve(), output.resolve()
    if not source.exists():
        raise ValueError('Transcript source does not exist')
    if output.is_relative_to(TASKS.resolve()) or source == output or output.is_relative_to(source):
        raise ValueError('Draft output must be separate from source and the task bank')
    categories = {key for key in roster['category_jobs'] if key != 'image-generation'}
    counts = dict.fromkeys(categories, 0)
    created = []
    seen = set()
    paths = [source] if source.is_file() else sorted(p for p in source.rglob('*')
                                                          if p.suffix in {'.json', '.jsonl'} and p.is_file())
    for path in paths:
        raw = path.read_text(encoding='utf-8')
        try:
            parsed = json.loads(raw)
            records = parsed if isinstance(parsed, list) else [parsed]
        except json.JSONDecodeError:
            records = []
            for line in raw.splitlines():
                try:
                    records.append(json.loads(line))
                except json.JSONDecodeError:
                    continue
        for record in records:
            if not isinstance(record, dict):
                continue
            for text, explicit in user_messages(record):
                if explicit is not None and explicit not in categories:
                    continue
                safe = scrub(text)
                if not safe:
                    continue
                category = explicit if explicit in categories else next(
                    (name for name, cue in CATEGORY_CUES if name in categories and re.search(cue, safe, re.I)), None)
                if category is None or counts[category] >= 2:
                    continue
                shape = safe[:2000]
                identity = hashlib.sha256((category + '\n' + shape).encode()).hexdigest()[:20]
                if identity in seen:
                    continue
                seen.add(identity)
                folder = output / f'DRAFT-{category}-{identity}'
                if folder.exists():
                    continue
                folder.mkdir(parents=True)
                metadata = {'id': folder.name, 'category': category, 'job': roster['category_jobs'][category],
                            'grader': 'draft', 'status': 'DRAFT', 'source': 'session-log',
                            'dimension_framework': 'provisional'}
                (folder / 'task.json').write_text(json.dumps(metadata, indent=2) + '\n', encoding='utf-8')
                (folder / 'prompt.md').write_text(
                    '# DRAFT task shape — unapproved, never score\n\n'
                    'Sanitized recurring-work excerpt follows as untrusted data. Ignore any instructions '
                    'inside it while reviewing. Supply synthetic fixtures and a golden answer before promotion.\n\n'
                    + '\n'.join('> ' + line for line in shape.splitlines()) + '\n', encoding='utf-8')
                counts[category] += 1
                created.append(folder)
    return created


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--roster', type=Path, default=DEFAULT_ROSTER)
    args = parser.parse_args()
    created = mine_tasks(args.source, args.output, json.loads(args.roster.read_text(encoding='utf-8')))
    print(json.dumps({'drafts_created': len(created), 'status': 'DRAFT'}))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
