"""Per-vendor spare allowance gate; callers retain whether a batch is running.

Answers and judges call decide() separately with their own vendor. No state is
persisted. The CLI's --running flag selects the continuation threshold.
"""
from __future__ import annotations

import argparse
from collections.abc import Callable, Mapping
from datetime import datetime, timedelta, timezone
import json
import math
from pathlib import Path
import subprocess
from typing import Any


LIMITS_SCRIPT = Path(__file__).resolve().parents[1] / 'vendor-limits.ps1'


def read_limits(vendor: str) -> dict[str, Any]:
    """Read the existing vendor CLI JSON; Google has no quota reader yet."""
    if vendor == 'google':
        return {'vendor': vendor, 'left_percent': None, 'resets_at_utc': None}
    result = subprocess.run(
        ['pwsh', '-NoProfile', '-File', str(LIMITS_SCRIPT), '-Vendor', vendor, '-Json', '-Weekly'],
        check=True, capture_output=True, text=True, timeout=60,
    )
    return json.loads(result.stdout)


def decide(
    vendor: str, *, running: bool = False, now: datetime | None = None,
    reader: Callable[[str], Mapping[str, Any]] = read_limits,
) -> dict[str, Any]:
    """Return start/continue/stop/queued and a stable machine-readable reason.

    Missing or malformed evidence queues even an active batch, so callers must
    dispatch only on start or continue. Expired resets stop an active batch and
    queue a new one pending a fresh reading; they never imply renewed allowance.
    """
    if vendor not in {'claude', 'codex', 'google'}:
        raise ValueError('Unsupported vendor')
    now = now if now is not None else datetime.now(timezone.utc)
    if now.tzinfo is None or now.utcoffset() is None:
        raise ValueError('now must be timezone-aware')

    def decision(action: str, reason: str) -> dict[str, Any]:
        return {'vendor': vendor, 'decision': action, 'reason': reason}

    try:
        reading = reader(vendor)
    except (OSError, ValueError, subprocess.SubprocessError):
        return decision('queued', 'reading_unavailable')
    if not isinstance(reading, Mapping):
        return decision('queued', 'reading_unavailable')
    if reading.get('vendor') != vendor:
        return decision('queued', 'vendor_mismatch')
    left = reading.get('left_percent')
    if (isinstance(left, bool) or not isinstance(left, (int, float))
            or not math.isfinite(left) or not 0 <= left <= 100):
        return decision('queued', 'allowance_unreadable')
    try:
        observed = datetime.fromisoformat(reading.get('observed_at_utc').replace('Z', '+00:00'))
        if observed.tzinfo is None or observed.utcoffset() is None:
            raise ValueError('Observation has no timezone')
    except (AttributeError, TypeError, ValueError):
        return decision('queued', 'stale_reading')
    if now - observed > timedelta(hours=2):
        return decision('queued', 'stale_reading')
    raw_reset = reading.get('resets_at_utc')
    try:
        reset = datetime.fromisoformat(raw_reset.replace('Z', '+00:00'))
        if reset.tzinfo is None or reset.utcoffset() is None:
            raise ValueError('Reset has no timezone')
    except (AttributeError, TypeError, ValueError):
        return decision('queued', 'reset_unreadable')
    remaining = reset - now
    if remaining <= timedelta(0):
        return decision('stop' if running else 'queued', 'reset_expired')
    if remaining >= timedelta(hours=18):
        return decision('stop' if running else 'queued', 'outside_window')
    if reading.get('blocked'):
        return decision('stop' if running else 'queued', 'vendor_blocked')
    if left <= 7:
        return decision('stop', 'safety_margin')
    if running:
        return decision('continue', 'within_window')
    if left <= 15:
        return decision('queued', 'below_start_threshold')
    return decision('start', 'spare_allowance')


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--vendor', required=True, choices=('claude', 'codex', 'google'))
    parser.add_argument('--running', action='store_true')
    parser.add_argument('--json', action='store_true')
    args = parser.parse_args(argv)
    result = decide(args.vendor, running=args.running)
    print(json.dumps(result) if args.json else
          f"{result['vendor']}: {result['decision']} ({result['reason']})")
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
