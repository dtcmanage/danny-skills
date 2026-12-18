#!/usr/bin/env python3
"""Replay a recorded coordinator bootstrap against two dt-build script trees and compare output size.

Measurement tool, not a gate. It never touches the live run: inside a private user+mount namespace
(`unshare -rm`) it bind-mounts FRESH copies of the run folder and build folder over their original
paths, points XDG data/cache and DT_BUILD_STATE_DIR at scratch, then for each script tree:

  * verifies the authority digest before and after (manifest hash and digest file hashes),
  * runs read-coordinator-state.ps1 (plan + every part, as a coordinator would),
  * when the tree supports -Full, also runs the complete -Full read and proves every mandatory
    original, the checkpoint and the roadmap rows are byte-identical between the two displays,
  * replays every rulebook load from the recorded calls in one fake session, appending each
    displayed output to a fake transcript as a model-visible tool result, then loads entry twice.

Per call, a replayed component replaces its recorded size; calls the change cannot affect keep
their recorded size (and recorded text for token counts). Tokens use tiktoken cl100k_base as a
proxy. Inputs:
  --calls    JSON list of {tool_use_id, result_chars, command} in transcript order
  --results  JSON object {index: model-visible text} for the same calls (token counts)
  --tree LABEL=DIR  dt-build scripts directory (repeat; the first label is the baseline)
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

STATE = 'read-coordinator-state.ps1'
RULEBOOK = 'read-coordinator-rulebook.ps1'
FAKE_SESSION = '7e57c0de-0000-4000-8000-00000000c0de'


def sha256_file(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def rulebook_sections(command: str) -> list[str]:
    """Sections a recorded command loads, in order ('entry' when none is named)."""
    if RULEBOOK not in command:
        return []
    loop = re.search(r'for s in ([\w\s-]+?); do[^;]*' + re.escape(RULEBOOK), command)
    if loop:
        return loop.group(1).split()
    named = re.findall(re.escape(RULEBOOK) + r'"?[^;|]*?-Section\s+([\w-]+)', command)
    return named or ['entry']


def display_limit(command: str):
    """Apply a recorded `| head -N` / `| head -c N` directly after the rulebook call."""
    match = re.search(re.escape(RULEBOOK) + r'[^;|]*\|\s*head\s+(-c\s*)?-?(\d+)', command)
    if not match:
        return lambda text: text
    count = int(match.group(2))
    if match.group(1):
        return lambda text: text[:count]
    return lambda text: ''.join(text.splitlines(keepends=True)[:count])


def run(args: list[str], env: dict, cwd: str) -> subprocess.CompletedProcess:
    return subprocess.run(args, env=env, cwd=cwd, capture_output=True, text=True)


def inner(config: dict) -> dict:
    for source, target in ((config['run_copy'], config['run_path']), (config['build_copy'], config['build_path'])):
        subprocess.run(['mount', '--bind', source, target], check=True)
    scripts = Path(config['scripts'])
    work = Path(config['work'])
    env = {k: v for k, v in os.environ.items() if k not in ('CLAUDE_CODE_SESSION_ID', 'CODEX_THREAD_ID')}
    env.update(XDG_DATA_HOME=str(work / 'xdg-data'), XDG_CACHE_HOME=str(work / 'xdg-cache'), DT_BUILD_STATE_DIR=str(work / 'state'),
               DT_BUILD_RULEBOOK_CACHE_DIR=str(work / 'rulebook-cache'))
    cwd = config['build_path']
    pwsh = ['pwsh', '-NoProfile', '-File']
    run_folder, checkpoint = config['run_path'], str(Path(config['build_path']) / config['checkpoint_name'])
    result: dict = {'label': config['label']}

    def verify() -> dict:
        out = run(pwsh + [str(scripts / 'verify-authority-digest.ps1'), '-RunFolder', run_folder, '-BuildStatePath', checkpoint, '-PreferDigest'], env, cwd)
        files = {name: sha256_file(Path(run_folder) / name) for name in ('authority-digest.md', 'authority-digest.json', 'authority-digest.json.sha256')}
        return {'exit': out.returncode, 'manifest_sha256': (json.loads(out.stdout)['manifest_sha256'] if out.returncode == 0 else None), 'files': files, 'stderr': out.stderr[-500:]}

    def state(*extra: str) -> dict:
        base = pwsh + [str(scripts / STATE), '-RunFolder', run_folder, '-RunId', config['run_id'], '-BuildStatePath', checkpoint, '-CoordinatorId', config['coordinator_id'], *extra]
        first = run(base, env, cwd)
        if first.returncode != 0:
            raise SystemExit(f"{config['label']} state read failed: {first.stderr[-800:]}")
        calls = [first.stdout]
        try:
            plan = json.loads(first.stdout)
        except json.JSONDecodeError:
            body = first.stdout[:-1] if first.stdout.endswith('\n') else first.stdout
            return {'calls': calls, 'displayed': body, 'parts': 0}
        displayed = ''
        for part in range(1, plan['parts'] + 1):
            served = run(base + ['-Part', str(part), '-ExpectSha', plan['sha256']], env, cwd)
            if served.returncode != 0:
                raise SystemExit(f"{config['label']} part {part} failed: {served.stderr[-800:]}")
            calls.append(served.stdout)
            body = served.stdout.split('\n', 1)[1]
            if part == plan['parts']:
                body = body.split('\n\n## Final-part refreshed evidence', 1)[0]
            displayed += body[:-1] if body.endswith('\n') else body
        if hashlib.sha256(displayed.encode()).hexdigest() != plan['sha256']:
            raise SystemExit(f"{config['label']} multipart sha does not match the displayed text")
        return {'calls': calls, 'displayed': displayed, 'parts': plan['parts'], 'plan': plan}

    result['verify_before'] = verify()
    result['state'] = state()
    supports_full = '[switch]$Full' in (scripts / STATE).read_text()
    if supports_full:
        full = state('-Full')
        result['state_full_chars'] = len(full['displayed'])
        marker = '\n\n## Mandatory original (full): '
        compact, complete = result['state']['displayed'], full['displayed']
        checkpoint_block = complete.split('## Checkpoint (full): ', 1)[1].split('\n\n## Verified run identity', 1)[0]
        roadmap_block = complete.split('## Current roadmap rows', 1)[1].split('\n## Diagnostics\n', 1)[0]
        result['authority_identical'] = {
            'mandatory_originals': compact[compact.index(marker):] == complete[complete.index(marker):],
            'mandatory_original_count': complete.count(marker),
            'checkpoint': ('## Checkpoint (full): ' + checkpoint_block + '\n\n## Verified run identity') in compact,
            'roadmap_rows': ('## Current roadmap rows' + roadmap_block + '\n## Diagnostics\n') in compact,
        }
    # Rulebook: one fake session; every displayed output becomes a model-visible tool result.
    claude_dir = work / 'claude'
    transcript = claude_dir / 'projects' / 'replay' / f'{FAKE_SESSION}.jsonl'
    transcript.parent.mkdir(parents=True, exist_ok=True)
    transcript.write_text('{"type":"user","message":{"role":"user","content":"replay"}}\n')
    rb_env = dict(env, CLAUDE_CODE_SESSION_ID=FAKE_SESSION, CLAUDE_CONFIG_DIR=str(claude_dir))

    def rulebook(section: str, limit=lambda text: text) -> str:
        out = run(pwsh + [str(scripts / RULEBOOK), '-CoordinatorHost', config['host'], '-Section', section], rb_env, cwd)
        if out.returncode != 0:
            raise SystemExit(f"{config['label']} rulebook {section} failed: {out.stderr[-800:]}")
        shown = limit(out.stdout)
        with transcript.open('a') as handle:
            row = {'type': 'user', 'message': {'role': 'user', 'content': [{'type': 'tool_result', 'tool_use_id': 'replay', 'content': shown.rstrip('\n')}]}}
            handle.write(json.dumps(row) + '\n')
        return shown

    result['rulebook_calls'] = {}
    for index, call in enumerate(config['calls']):
        sections = rulebook_sections(call['command'])
        if sections:
            limit = display_limit(call['command'])
            result['rulebook_calls'][str(index)] = [{'section': s, 'text': rulebook(s, limit)} for s in sections]
    result['entry_twice'] = [len(rulebook('entry')), len(rulebook('entry'))]
    result['verify_after'] = verify()
    return result


def outer(args: argparse.Namespace) -> dict:
    calls = json.loads(Path(args.calls).read_text())
    texts = json.loads(Path(args.results).read_text()) if args.results else {}
    import tiktoken
    encoding = tiktoken.get_encoding('cl100k_base')
    tokens = lambda text: len(encoding.encode(text, disallowed_special=()))
    scratch = Path(args.scratch)
    trees = [item.split('=', 1) for item in args.tree]
    replays = {}
    for label, scripts in trees:
        work = Path(tempfile.mkdtemp(prefix=f'replay-{label}-', dir=scratch))
        run_copy, build_copy = work / 'run', work / 'build'
        shutil.copytree(args.run_copy, run_copy, symlinks=True)
        shutil.copytree(args.build_copy, build_copy, symlinks=True)
        (work / 'state').mkdir()
        shutil.copy2(args.registry, work / 'state' / 'active-runs.json')
        for name in ('xdg-data', 'xdg-cache'):
            (work / name).mkdir()
        config = {'label': label, 'scripts': scripts, 'work': str(work), 'run_copy': str(run_copy), 'run_path': args.run_path,
                  'build_copy': str(build_copy), 'build_path': args.build_path, 'checkpoint_name': args.checkpoint_name,
                  'run_id': args.run_id, 'coordinator_id': args.coordinator_id, 'host': args.host, 'calls': calls}
        config_path = work / 'config.json'
        config_path.write_text(json.dumps(config))
        out = subprocess.run(['unshare', '-rm', sys.executable, __file__, '--inner', str(config_path)], capture_output=True, text=True)
        if out.returncode != 0:
            raise SystemExit(f'{label} replay failed: {out.stderr[-2000:]}')
        replays[label] = json.loads(out.stdout)
        replays[label]['work'] = str(work)
    state_indexes = [i for i, call in enumerate(calls) if STATE in call['command'] and not rulebook_sections(call['command'])]
    base_label = trees[0][0]
    rows = []
    totals = {label: {'chars': 0, 'tokens': 0} for label, _ in trees}
    recorded_total = {'chars': 0, 'tokens': 0}
    for index, call in enumerate(calls):
        recorded_chars = call.get('result_chars') or 0
        recorded_text = texts.get(str(index), '')
        recorded_total['chars'] += recorded_chars
        recorded_total['tokens'] += tokens(recorded_text)
        row = {'index': index, 'recorded_chars': recorded_chars, 'kind': 'unchanged'}
        for label, _ in trees:
            replay = replays[label]
            if index in state_indexes:
                position = state_indexes.index(index)
                served = replay['state']['calls']
                text = served[position] if position < len(served) else ''
                chars, tok = len(text), tokens(text)
                row['kind'] = 'state'
            elif str(index) in replay['rulebook_calls']:
                base_parts = replays[base_label]['rulebook_calls'][str(index)]
                parts = replay['rulebook_calls'][str(index)]
                chars = recorded_chars - sum(len(p['text']) for p in base_parts) + sum(len(p['text']) for p in parts)
                tok = tokens(recorded_text) - sum(tokens(p['text']) for p in base_parts) + sum(tokens(p['text']) for p in parts)
                row['kind'] = 'rulebook'
            else:
                chars, tok = recorded_chars, tokens(recorded_text)
            row[label] = {'chars': chars, 'tokens': tok}
            totals[label]['chars'] += chars
            totals[label]['tokens'] += tok
        rows.append(row)
    # A state plan can need fewer parts: count every served state output.
    for label, _ in trees:
        extra = replays[label]['state']['calls'][len(state_indexes):]
        totals[label]['chars'] += sum(len(t) for t in extra)
        totals[label]['tokens'] += sum(tokens(t) for t in extra)
    summary = {
        'recorded': recorded_total,
        'totals': totals,
        'state': {label: {'outputs': [len(t) for t in replays[label]['state']['calls']], 'displayed_chars': len(replays[label]['state']['displayed']),
                          'parts': replays[label]['state']['parts'], 'full_chars': replays[label].get('state_full_chars')} for label, _ in trees},
        'authority_identical': {label: replays[label].get('authority_identical') for label, _ in trees},
        'verify': {label: {'before': replays[label]['verify_before'], 'after': replays[label]['verify_after']} for label, _ in trees},
        'entry_twice': {label: replays[label]['entry_twice'] for label, _ in trees},
        'rows': rows,
        'work': {label: replays[label]['work'] for label, _ in trees},
    }
    return summary


def main() -> int:
    if len(sys.argv) == 3 and sys.argv[1] == '--inner':
        print(json.dumps(inner(json.loads(Path(sys.argv[2]).read_text()))))
        return 0
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    for name in ('calls', 'run-copy', 'run-path', 'build-copy', 'build-path', 'registry', 'run-id', 'coordinator-id', 'scratch', 'out'):
        parser.add_argument('--' + name, required=True)
    parser.add_argument('--results')
    parser.add_argument('--checkpoint-name', default='_build-state.md')
    parser.add_argument('--host', default='claude', choices=('claude', 'codex'))
    parser.add_argument('--tree', action='append', required=True, help='LABEL=<dt-build scripts dir>; first is the baseline')
    args = parser.parse_args()
    summary = outer(args)
    Path(args.out).write_text(json.dumps(summary, indent=1))
    for label, total in summary['totals'].items():
        print(f"{label}: {total['chars']} chars, {total['tokens']} tokens (recorded {summary['recorded']['chars']} chars, {summary['recorded']['tokens']} tokens)")
    return 0


if __name__ == '__main__':
    sys.exit(main())
