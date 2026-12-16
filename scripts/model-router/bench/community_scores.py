"""Import operator-downloaded public scores; never fetch URLs or call vendors.

Input CSV headers / JSON array keys: model, effort (optional), source (benchmark
name), metric, score, published_date (YYYY-MM-DD). Scores must already be 0-100
percentage points, higher better, in the source map's metric. Blank scores are
missing. Model and published effort identifiers match exactly, without aliases.
Contenders are a JSON array of {model, effort}; an omitted effort is null.

Output records cover every contender/category, with null community_score for
own-only quality. Each sources entry retains raw_score, normalized_score, source,
URL, metric, published_date and matched_effort (null = effort not published).
The latest matching result per source is used, preferring an effort-specific
result on the same date. Each source is min-max normalized over matched
contenders only; a zero range gives 1. Multiple mapped sources are averaged
equally over those available to that contender. Public leaders include exported
non-contenders. pre_screen compares raw percentage points, never normalized scores.

CLI: --input export.csv --contenders contenders.json [--output scores.json].
"""
from __future__ import annotations

import argparse
import csv
from datetime import date
import json
import math
from pathlib import Path
from typing import Any

BENCH = Path(__file__).resolve().parent
DEFAULT_SOURCES = BENCH / 'community-sources.json'
DEFAULT_OUTPUT = BENCH.parents[3] / 'model-router/state/bench/community-scores.json'


def pre_screen(score: float | None, leader: float | None, *, incumbent: bool = False) -> bool:
    """Return whether to run: only a known deficit strictly above 15 excludes."""
    return incumbent or score is None or leader is None or leader - score <= 15


def read_scores(path: Path) -> list[dict[str, Any]]:
    """Read the documented local CSV/JSON row format, rejecting invalid scores."""
    if path.suffix.lower() == '.csv':
        with path.open(encoding='utf-8-sig', newline='') as stream:
            rows = list(csv.DictReader(stream))
    elif path.suffix.lower() == '.json':
        rows = json.loads(path.read_text(encoding='utf-8'))
    else:
        raise ValueError('Input must be CSV or JSON')
    if not isinstance(rows, list):
        raise ValueError('Score input must be an array of rows')
    result = []
    for row in rows:
        if not isinstance(row, dict):
            raise ValueError('Score row must be an object')
        for key in ('model', 'source', 'metric', 'published_date'):
            if not isinstance(row.get(key), str) or not row[key].strip():
                raise ValueError(f'Missing or invalid {key}')
        published = date.fromisoformat(row['published_date']).isoformat()
        effort = row.get('effort') or None
        if effort is not None and not isinstance(effort, str):
            raise ValueError('Effort must be a string or null')
        value = row.get('score')
        if value is None or value == '':
            continue
        if isinstance(value, bool):
            raise ValueError('Score must be numeric')
        score = float(value)
        if not math.isfinite(score) or not 0 <= score <= 100:
            raise ValueError('Score must be finite percentage points in 0-100')
        result.append(dict(model=row['model'], effort=effort, source=row['source'],
                           metric=row['metric'], score=score, published_date=published))
    return result


def _latest(rows: list[dict[str, Any]]) -> dict[str, Any] | None:
    if not rows:
        return None
    key = max((r['published_date'], r['effort'] is not None) for r in rows)
    latest = [r for r in rows if (r['published_date'], r['effort'] is not None) == key]
    if len({r['score'] for r in latest}) != 1:
        raise ValueError('Conflicting scores for the same model/effort/source/date')
    return latest[0]


def import_scores(input_path: Path, contenders: list[dict[str, Any]], *,
                  output_path: Path = DEFAULT_OUTPUT,
                  sources_path: Path = DEFAULT_SOURCES) -> dict[str, Any]:
    """Write ranking input at output_path and return the same JSON-compatible data."""
    rows = read_scores(input_path)
    source_map = json.loads(sources_path.read_text(encoding='utf-8'))
    identities = []
    for contender in contenders:
        model, effort = contender.get('model'), contender.get('effort') or None
        if not isinstance(model, str) or not model or (effort is not None and not isinstance(effort, str)):
            raise ValueError('Contender requires model and optional string effort')
        if (model, effort) in identities:
            raise ValueError('Duplicate contender model/effort')
        identities.append((model, effort))
    records = []
    for category, sources in source_map['categories'].items():
        category_records = [dict(model=m, effort=e, category=category, sources=[])
                            for m, e in identities]
        for source in sources:
            public = [r for r in rows if r['source'] == source['name'] and r['metric'] == source['metric']]
            # Stale historical results must not establish the public leader.
            public_latest = [_latest([r for r in public if (r['model'], r['effort']) == identity])
                             for identity in sorted({(r['model'], r['effort']) for r in public},
                                                    key=lambda pair: (pair[0], pair[1] or ''))]
            leader = max((r['score'] for r in public_latest), default=None)
            matched = [_latest([r for r in public if r['model'] == m and r['effort'] in (None, e)])
                       for m, e in identities]
            values = [r['score'] for r in matched if r is not None]
            if not values:
                continue
            low, high = min(values), max(values)
            for record, match in zip(category_records, matched):
                if match is None:
                    continue
                normalized = (match['score'] - low) / (high - low) if high != low else 1.0
                record['sources'].append(dict(source=source['name'], url=source['url'],
                    metric=source['metric'], raw_score=match['score'], normalized_score=normalized,
                    published_date=match['published_date'], matched_effort=match['effort'],
                    public_leader_score=leader))
        for record in category_records:
            scores = [s['normalized_score'] for s in record['sources']]
            record['community_score'] = sum(scores) / len(scores) if scores else None
            record['own_only'] = not scores
        records.extend(category_records)
    output = dict(schema_version=1, dimension_framework=source_map['dimension_framework'],
                  output_path=str(output_path), records=records)
    output_path.parent.mkdir(parents=True, exist_ok=True)
    output_path.write_text(json.dumps(output, indent=2, allow_nan=False) + '\n', encoding='utf-8')
    return output


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--input', type=Path, required=True)
    parser.add_argument('--contenders', type=Path, required=True)
    parser.add_argument('--sources', type=Path, default=DEFAULT_SOURCES)
    parser.add_argument('--output', type=Path, default=DEFAULT_OUTPUT)
    args = parser.parse_args()
    try:
        import_scores(args.input, json.loads(args.contenders.read_text(encoding='utf-8')),
                      sources_path=args.sources, output_path=args.output)
    except (OSError, ValueError) as error:
        parser.error(str(error))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
