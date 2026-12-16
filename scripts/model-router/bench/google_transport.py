"""Fail-closed Antigravity adapter using only documented local capabilities.

AGY_BINARY overrides the historical default ~/.local/share/gemini-neon-eval/bin/agy.
Local 1.5.25 help documents --sandbox, --mode plan and --settings, but local
settings documentation does not establish a way to disable all tools, MCP and
plugins. Until that contract is available, no prompt is sent. Output schemas,
stdin framing and process-group timeout behavior must be verified before enabling
execution; JSON usage fields must never be guessed or estimated.
"""
from __future__ import annotations

import os
import re
import subprocess
from pathlib import Path
from typing import Any, Callable

_VERSIONS: dict[str, str | None] = {}


def failure_cause(redacted_stderr: str) -> tuple[str, str]:
    """Classify sanitized diagnostics without returning any diagnostic text."""
    if re.search(r'\b(quota|rate limit)\b', redacted_stderr, re.I):
        return 'quota', 'quota'
    if re.search(r'\b(login|log in|sign in)\b', redacted_stderr, re.I):
        return 'environment', 'login'
    return 'environment', 'unverified'


def call(request: dict[str, Any], *, binary: Path | None = None,
         runner: Callable[..., Any] = subprocess.run, timeout: float = 300) -> dict[str, Any]:
    """Reject unsafe execution before any untrusted prompt reaches the CLI."""
    binary = Path(binary or os.environ.get('AGY_BINARY', str(Path.home() / '.local/share/gemini-neon-eval/bin/agy'))).expanduser()
    result: dict[str, Any] = {
        'status': 'unknown', 'answer': None, 'usage': None,
        'time_to_first_token_ms': None, 'cli_version': None, 'duration_ms': 0,
        'failure_category': 'environment', 'root_cause': 'unverified',
    }
    if request.get('vendor', 'google') != 'google' or request.get('images'):
        return {**result, 'detail': 'Unsupported Antigravity request'}
    if not binary.is_file():
        return {**result, 'detail': f'Antigravity CLI not found at {binary}'}
    key = str(binary)
    if key not in _VERSIONS:
        env = {k: os.environ[k] for k in ('HOME', 'PATH', 'LANG') if k in os.environ}
        try:
            version = runner([key, '--version'], capture_output=True, text=True, timeout=15, env=env)
            _VERSIONS[key] = version.stdout.strip() if version.returncode == 0 and re.fullmatch(r'\d+\.\d+\.\d+\s*', version.stdout) else None
        except (OSError, subprocess.SubprocessError):
            _VERSIONS[key] = None
    return {**result, 'cli_version': _VERSIONS[key],
            'detail': 'Antigravity execution disabled: local documentation does not establish settings to disable all tools, MCP and plugins'}
