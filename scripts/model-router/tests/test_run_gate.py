"""run-gate.sh (AI-179): exit markers for normal exits; no passing marker after SIGINT.

Only processes started by these tests are signalled, through their own new session.
"""
from __future__ import annotations

import json
import os
import signal
import subprocess
import sys
import time
from datetime import datetime
from pathlib import Path

import pytest

RUNNER = Path(__file__).resolve().parents[1] / "run-gate.sh"

pytestmark = pytest.mark.skipif(sys.platform == "win32", reason="POSIX runner")


def run(log: Path, *command: str) -> subprocess.CompletedProcess:
    return subprocess.run(["bash", str(RUNNER), str(log), "--", *command], capture_output=True, text=True, timeout=60)


def marker(log: Path) -> dict:
    return json.loads(Path(str(log) + ".exit.json").read_text())


def test_runner_is_executable_in_git() -> None:
    mode = subprocess.run(["git", "-C", str(RUNNER.parent), "ls-files", "-s", RUNNER.name], capture_output=True, text=True, check=True).stdout
    assert mode.startswith("100755"), mode


@pytest.mark.parametrize("code", [0, 3])
def test_exit_code_and_output_are_recorded(tmp_path: Path, code: int) -> None:
    log = tmp_path / "nested" / "gate.log"
    result = run(log, "bash", "-c", f'echo "release gate GREEN at x"; echo err >&2; exit {code}')
    assert result.returncode == code
    assert log.read_text() == "release gate GREEN at x\nerr\n"
    record = marker(log)
    assert record["exit_code"] == code and record["runner"] == "run-gate.sh/1"
    assert record["argv"] == ["bash", "-c", f'echo "release gate GREEN at x"; echo err >&2; exit {code}']
    started = datetime.fromisoformat(record["started_utc"].replace("Z", "+00:00"))
    finished = datetime.fromisoformat(record["finished_utc"].replace("Z", "+00:00"))
    assert started <= finished
    assert not list(tmp_path.glob("nested/*.tmp.*"))


def test_argv_with_quotes_and_control_characters_is_valid_json(tmp_path: Path) -> None:
    log = tmp_path / "gate.log"
    odd = 'a "quoted" \\ back\ttab\nnewline\x01ctl'
    assert run(log, "printf", "%s", odd).returncode == 0
    assert marker(log)["argv"] == ["printf", "%s", 'a "quoted" \\ back\ttab\nnewlinectl']


def test_stale_marker_is_removed_before_the_run(tmp_path: Path) -> None:
    log = tmp_path / "gate.log"
    Path(str(log) + ".exit.json").write_text('{"exit_code":0}')
    run(log, "bash", "-c", "exit 4")
    assert marker(log)["exit_code"] == 4


def test_usage_errors_write_nothing(tmp_path: Path) -> None:
    log = tmp_path / "gate.log"
    for args in ([str(log)], [str(log), "true"], [str(log), "x", "true"]):
        result = subprocess.run(["bash", str(RUNNER), *args], capture_output=True, text=True, timeout=30)
        assert result.returncode == 2 and "usage" in result.stderr
    assert not Path(str(log) + ".exit.json").exists()


def _reset_sigint() -> None:
    signal.signal(signal.SIGINT, signal.SIG_DFL)


@pytest.mark.parametrize("gate", ["sleep 30", "trap 'exit 130' INT; sleep 30 & wait"])
def test_sigint_to_the_process_group_leaves_no_passing_marker(tmp_path: Path, gate: str) -> None:
    log = tmp_path / "gate.log"
    proc = subprocess.Popen(["bash", str(RUNNER), str(log), "--", "bash", "-c", f"echo started; {gate}"],
                            start_new_session=True, preexec_fn=_reset_sigint)
    try:
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline and "started" not in (log.read_text() if log.exists() else ""):
            time.sleep(0.05)
        assert "started" in log.read_text()
        time.sleep(0.2)
        os.killpg(proc.pid, signal.SIGINT)  # the group this test created, like a terminal Ctrl-C
        proc.wait(timeout=20)
    finally:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGKILL)
            proc.wait(timeout=10)
    exit_file = Path(str(log) + ".exit.json")
    assert proc.returncode != 0
    assert not exit_file.exists() or marker(log)["exit_code"] != 0
