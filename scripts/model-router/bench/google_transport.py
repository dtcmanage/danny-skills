"""Antigravity 1.5.25 print transport; uses the CLI's existing local sign-in.

Interface verified with local --help. Text mode exposes neither usage nor TTFT;
no estimates are substituted. No credential file is opened by this adapter.
"""
from __future__ import annotations

import os
import re
import subprocess
import time
from pathlib import Path
from typing import Any, Callable


def call(request: dict[str, Any], *, binary: Path | None = None,
         runner: Callable[..., Any] = subprocess.run, timeout: float = 300) -> dict[str, Any]:
    """Map the engine dispatch request to a single noninteractive CLI turn."""
    binary = binary or Path.home() / '.local/share/gemini-neon-eval/bin/agy'
    env = {key: os.environ[key] for key in ('HOME', 'PATH', 'LANG', 'TMPDIR') if key in os.environ}
    result: dict[str, Any] = {'status': 'unknown', 'answer': None, 'usage': None,
                              'time_to_first_token_ms': None, 'cli_version': None}
    started = time.perf_counter()
    try:
        version = runner([str(binary), '--version'], capture_output=True, text=True,
                         timeout=15, env=env)
        if version.returncode or not re.fullmatch(r'\d+\.\d+\.\d+\s*', version.stdout):
            raise ValueError('version unavailable')
        result['cli_version'] = version.stdout.strip()
        if request.get('vendor', 'google') != 'google' or request.get('images'):
            raise ValueError('unsupported request')
        command = [str(binary), '--model', request['model'], '--output-format', 'text',
                   '--disable-slash-commands']
        if request.get('effort'):
            command += ['--effort', request['effort']]
        command += ['--print', request['prompt']]
        reply = runner(command, capture_output=True, text=True, timeout=timeout, env=env)
        if reply.returncode:
            result.update(failure_category='environment', detail='Antigravity CLI failed')
        else:
            result.update(status='ok', answer=reply.stdout)
    except (OSError, ValueError, KeyError, subprocess.SubprocessError):
        result.update(failure_category='environment', detail='Antigravity invocation unavailable')
    result['duration_ms'] = round((time.perf_counter() - started) * 1000)
    return result
