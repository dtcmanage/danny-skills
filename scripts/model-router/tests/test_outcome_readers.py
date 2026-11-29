"""Append-only outcome snapshots must count once in both Python readers."""
from __future__ import annotations

import json
from pathlib import Path
import subprocess
import sys

import pytest

ROUTER = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROUTER))
sys.path.insert(0, str(ROUTER / "bench"))
import cost_report
import bench_outcomes


@pytest.fixture
def ledger(tmp_path, monkeypatch):
    monkeypatch.setenv("DT_MODEL_ROUTER_STATE", str(tmp_path))
    started = dict(key="dispatch:one", source="bench", status="unknown",
                   execution_result="started", duration_ms=None,
                   response=dict(failure_category="environment", detail="quota blocked"))
    finished = started | dict(status="pass", execution_result="success", duration_ms=42,
                              response={})
    rows = [dict(marker="before"), started, dict(marker="between"), finished,
            dict(marker="after")]
    path = tmp_path / "outcomes.jsonl"
    path.write_text("\n".join(json.dumps(row) for row in rows) + "\n")
    return path, finished


def test_cost_report_last_snapshot_and_unkeyed_order(ledger):
    path, finished = ledger
    rows = cost_report.load_outcomes(path)
    assert rows == [dict(marker="before"), finished, dict(marker="between"), dict(marker="after")]
    assert sum(row.get("duration_ms") or 0 for row in rows) == 42
    assert len(cost_report.load_jsonl(path)) == 5  # Other JSONL files retain all events.


def test_bench_last_snapshot_and_winning_line_number(ledger):
    path, finished = ledger
    rows = list(bench_outcomes.read_rows(path))
    assert rows == [(1, dict(marker="before")), (4, finished),
                    (3, dict(marker="between")), (5, dict(marker="after"))]
    counts = bench_outcomes.score_counts(row for _, row in rows if row.get("source") == "bench")
    assert counts == dict(passed=1, failed=0, scored=1, excluded=0, pass_rate=1.0)


@pytest.mark.parametrize("mode", ["--summary", "--quota-blocked"])
def test_bench_cli_does_not_count_superseded_snapshot(ledger, mode):
    path, _ = ledger
    result = subprocess.run([sys.executable, str(ROUTER / "bench/bench_outcomes.py"),
                             "--state", str(path.parent), mode], capture_output=True, text=True, check=True)
    if mode == "--summary":
        assert json.loads(result.stdout) == dict(job=None, tier=None, model=None, effort=None,
                                                     passed=1, failed=0, scored=1, excluded=0, pass_rate=1.0)
    else:
        assert result.stdout == ""
