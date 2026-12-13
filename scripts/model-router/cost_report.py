"""Weekly API-equivalent cost report for the model router (design: "Dollar cost
(API-equivalent) and the subscription-vs-API question").

Reads `<router state dir>/usage-all-sessions.jsonl` (written by
`skills/dt-build/scripts/collect-usage.py --all-sessions`) and
`references/model-router/api-prices.json`, and writes, per ET week (Monday-Sunday):

  <state>/cost-reports/weekly-<yyyy>-W<ww>.md
  <state>/cost-reports/weekly-<yyyy>-W<ww>.html
  <state>/cost-reports/latest.md   (copy of the most recent week's .md)

Deterministic, no network calls, no model calls. Read-only against the usage ledger.
"""
from __future__ import annotations

import argparse
from fnmatch import fnmatchcase
import html
import json
import math
import os
import re
import sqlite3
import subprocess
import sys
from dataclasses import dataclass, field
from datetime import date, datetime, timedelta, timezone
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from eastern_time import eastern_zone
from quota_history import read_history

ET_ZONE = eastern_zone()
UTC = timezone.utc

REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_PRICES_PATH = REPO_ROOT / "references" / "model-router" / "api-prices.json"
FRONTIER_MODELS_PATH = REPO_ROOT / "references" / "model-router" / "frontier-models.json"
ROUTER_EPOCHS_PATH = REPO_ROOT / "references" / "model-router" / "router-epochs.json"
BENCH_CONFIG_PATH = REPO_ROOT / "scripts" / "model-router" / "bench" / "bench-config.json"
WEEKLY_MINUTES = 10080
FIVE_HOUR_MINUTES = 300
CLOCK_SKEW = timedelta(minutes=5)
INFRASTRUCTURE_FAILURES = ("environment", "tooling", "capacity")
TRANSCRIPT_COUNTS = ("delegations", "routed", "unrouted", "native_denied", "native_executed", "native_unknown",
                     "direct_denied", "direct_executed", "direct_unknown", "workflow_calls", "spawn_agent",
                     "shell_calls_read", "shell_calls_unmeasured")


def load_router_epochs(path: Path) -> dict | None:
    """Read the repo's ET timeline; a bad optional timeline never blocks reporting."""
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        if data["schema_version"] != 1 or not isinstance(data["epochs"], list) or not isinstance(data["notes"], list):
            return None
        for epoch in data["epochs"]:
            start = datetime.strptime(epoch["start_et"], "%Y-%m-%dT%H:%M")
            if start.isoformat(timespec="minutes") != epoch["start_et"]:
                return None
            if not all(isinstance(epoch[key], str) and epoch[key] for key in ("id", "label")):
                return None
        for note in data["notes"]:
            if date.fromisoformat(note["date_et"]).isoformat() != note["date_et"]:
                return None
            if not isinstance(note["text"], str):
                return None
        return data
    except (OSError, ValueError, TypeError, KeyError):
        return None


def router_version_for_week(data: dict | None, year: int, week: int, rows: list[dict]) -> dict:
    if data is None:
        return {"lines": ["Router epochs unavailable."], "split": []}
    monday, sunday = week_bounds_et(year, week)
    end = datetime.combine(sunday + timedelta(days=1), datetime.min.time())
    epochs = sorted(data["epochs"], key=lambda item: item["start_et"])
    active = [item for item in epochs if datetime.fromisoformat(item["start_et"]) < end]
    started = [item for item in active if date.fromisoformat(item["start_et"][:10]) >= monday]
    def describe(item: dict) -> str:
        return f"{item['id']} — {item['label']} ({item['start_et'].replace('T', ' ')} ET)"
    lines = ["In effect at week's end: " + (describe(active[-1]) if active else "no epoch recorded.")]
    lines.extend("Started this week: " + describe(item) for item in started)
    lines.extend(f"Note {item['date_et']} ET: {item['text']}" for item in data["notes"]
                 if monday.isoformat() <= item["date_et"] <= sunday.isoformat())
    split = []
    if started:
        latest = started[-1]
        day = latest["start_et"][:10]
        for label, after in (("Before", False), ("After", True)):
            selected = [row for row in rows if (row["date_et"] >= day) == after]
            total = sum(row.get("delegations", 0) for row in selected)
            routed = sum(row.get("routed", 0) for row in selected)
            split.append([f"{label} {latest['id']} ({day} ET; start day counts after)",
                          str(total), str(routed), str(total - routed),
                          f"{100 * routed / total:.1f}%" if total else "n/a"])
    return {"lines": lines, "split": split}


# host (as recorded by collect-usage.py) -> report vendor label and the pricing-vendor tag
# used in api-prices.json.
VENDOR_INFO = {
    "claude": {"label": "Claude", "price_vendor": "anthropic", "subscription_key": "claude_max"},
    "codex": {"label": "Codex", "price_vendor": "openai", "subscription_key": "chatgpt_pro"},
}


def ensure_state_gitignore(state: Path) -> Path:
    """Mirror Get-RouterStateDir: runtime state is per machine and never synced by git."""
    state.mkdir(parents=True, exist_ok=True)
    ignore = state / ".gitignore"
    if not ignore.exists():
        try:
            with ignore.open("x", encoding="utf-8", newline="\n") as fh:
                fh.write("*\n")
        except FileExistsError:
            pass
    return state


def get_router_state_dir() -> Path:
    """Mirror Get-RouterStateDir in scripts/model-router/router-common.ps1."""
    env = os.environ.get("DT_MODEL_ROUTER_STATE")
    if env:
        return Path(env).resolve()
    script_dir = Path(__file__).resolve().parent
    try:
        proc = subprocess.run(
            ["git", "-C", str(script_dir), "rev-parse", "--path-format=absolute", "--git-common-dir"],
            capture_output=True, text=True, check=True,
        )
    except (OSError, subprocess.CalledProcessError) as err:
        raise RuntimeError("ROUTER_GIT_COMMON_DIR: Cannot locate main checkout.") from err
    common = proc.stdout.strip()
    if not common:
        raise RuntimeError("ROUTER_GIT_COMMON_DIR: Cannot locate main checkout.")
    main_checkout = Path(common).parent
    return (main_checkout.parent / "model-router" / "state").resolve()


def parse_ts(value: str | None) -> datetime | None:
    if not value:
        return None
    try:
        parsed = datetime.fromisoformat(str(value).replace("Z", "+00:00"))
    except ValueError:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=UTC)
    return parsed


def load_prices(path: Path) -> dict:
    return json.loads(path.read_text(encoding="utf-8"))


def load_usage_all_sessions(path: Path) -> tuple[list[dict], list[dict]]:
    """Split usage-all-sessions.jsonl into (usage rows, codex_rate_limit rows)."""
    usage: list[dict] = []
    rate: list[dict] = []
    if not path.is_file():
        return usage, rate
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line.strip():
            continue
        try:
            row = json.loads(line)
        except ValueError:
            continue
        if row.get("kind") == "usage":
            usage.append(row)
        elif row.get("kind") == "codex_rate_limit":
            rate.append(row)
    return usage, rate


def load_jsonl(path: Path) -> list[dict]:
    rows: list[dict] = []
    if path.is_file():
        for line in path.read_text(encoding="utf-8").splitlines():
            try:
                row = json.loads(line)
            except ValueError:
                continue
            if isinstance(row, dict):
                rows.append(row)
    return rows


def load_outcomes(path: Path) -> list[dict]:
    """Last snapshot per key, at its first position; retain unkeyed rows."""
    rows: list[dict] = []
    positions: dict[str, int] = {}
    for row in load_jsonl(path):
        key = row.get("key")
        if key and key in positions:
            rows[positions[key]] = row
        else:
            if key:
                positions[key] = len(rows)
            rows.append(row)
    return rows


def summarize_routing(rows: list[dict]) -> dict:
    stations: dict[str, dict] = {}
    distribution: dict[tuple[str, str], int] = {}
    for row in rows:
        item = stations.setdefault(row["workstation"], {"sessions": set(), "delegations": 0,
                                                       "routed": 0, "unrouted": 0})
        item["sessions"].add(row["session_id"])
        for key in ("delegations", "routed", "unrouted"):
            item[key] += row.get(key, 0)
        for field, axis in (("by_category", "Category"), ("by_job", "Job")):
            for name, count in row[field].items():
                distribution[axis, name] = distribution.get((axis, name), 0) + count
    return {"workstations": [{"workstation": name, **item, "sessions": len(item["sessions"])}
                              for name, item in sorted(stations.items())],
            "distribution": [{"axis": axis, "name": name, "delegations": count}
                             for (axis, name), count in sorted(distribution.items())]}


def resolve_price_key(model: str | None, models: dict) -> str | None:
    """Longest-prefix match: a logged model id often carries a date/version suffix
    (e.g. a snapshot tag) that the published price-table key does not. Never guess a
    price for a model that doesn't match a known key at all."""
    if not model:
        return None
    for key in sorted(models.keys(), key=len, reverse=True):
        if model == key or model.startswith(key + "-"):
            return key
    return None


def price_usage_row(row: dict, prices: dict) -> tuple[float | None, dict]:
    """Return (cost_usd or None if unpriced, the token dict actually priced/unpriced)."""
    models = prices.get("models", {})
    key = resolve_price_key(row.get("model"), models)
    tokens = row.get("tokens") or {}
    if (row.get("usage_incomplete") or not isinstance(tokens, dict)
            or any(type(value) is not int or value < 0 for value in tokens.values())):
        return None, tokens
    if key is None:
        return None, tokens
    entry = models[key]
    vendor = entry.get("vendor")
    expected_vendor = VENDOR_INFO.get(row.get("host"), {}).get("price_vendor")
    if expected_vendor and vendor != expected_vendor:
        # A price-table entry exists under this name but for the wrong vendor: treat as
        # unmatched rather than silently pricing with the wrong rate card.
        return None, tokens
    rates = entry.get("prices_usd_per_mtok") or {}
    inp = tokens.get("input", 0) or 0
    cw = tokens.get("cache_write", 0) or 0
    cr = tokens.get("cache_read", 0) or 0
    out = tokens.get("output", 0) or 0
    if vendor == "anthropic":
        # Legacy aggregate-only Claude writes have unknown cache duration.
        if cw:
            return None, tokens
        write_buckets = ("cache_write_5m", "cache_write_1h")
        needed = ("input", "cache_read", "output") + tuple(k for k in write_buckets if tokens.get(k, 0))
        if any(type(rates.get(k)) not in (int, float) or not math.isfinite(rates[k]) or rates[k] < 0 for k in needed):
            return None, tokens
        cost = (inp * rates["input"] + cr * rates["cache_read"] + out * rates["output"]
                + sum(tokens.get(k, 0) * rates[k] for k in write_buckets if tokens.get(k, 0))) / 1_000_000.0
        return cost, tokens
    if vendor == "openai":
        # Cache writes have their own published rate; never infer a missing rate.
        needed = ("input", "cached_input", "output") + (("cache_write",) if cw else ())
        if any(type(rates.get(k)) not in (int, float) or not math.isfinite(rates[k]) or rates[k] < 0 for k in needed):
            return None, tokens
        cost = (inp * rates["input"] + (cw * rates["cache_write"] if cw else 0)
                + cr * rates["cached_input"] + out * rates["output"]) / 1_000_000.0
        return cost, tokens
    return None, tokens


def iso_week_of(date_str: str) -> tuple[int, int]:
    d = date.fromisoformat(date_str)
    iso_year, iso_week, _ = d.isocalendar()
    return iso_year, iso_week


def week_label(iso_year: int, iso_week: int) -> str:
    return f"{iso_year}-W{iso_week:02d}"


def week_bounds_et(iso_year: int, iso_week: int) -> tuple[date, date]:
    """(Monday, Sunday) as ET calendar dates for this ISO week."""
    monday = date.fromisocalendar(iso_year, iso_week, 1)
    sunday = date.fromisocalendar(iso_year, iso_week, 7)
    return monday, sunday


def week_bounds_utc(iso_year: int, iso_week: int) -> tuple[datetime, datetime]:
    """[start, end) in UTC covering Monday 00:00 ET through the following Monday 00:00 ET."""
    monday, _ = week_bounds_et(iso_year, iso_week)
    start_et = datetime(monday.year, monday.month, monday.day, 0, 0, tzinfo=ET_ZONE)
    end_et = start_et + timedelta(days=7)
    return start_et.astimezone(UTC), end_et.astimezone(UTC)


def compute_blocked_intervals(readings: list[dict]) -> list[tuple[datetime, datetime]]:
    """Codex-only. From rate_limits.primary readings (used_percent, resets_at), build
    intervals where that window's quota sat at 100% until either resets_at or the next
    reading below 100%, whichever is earlier. No dollar figure is ever attached to
    blocked time; this is elapsed time only."""
    parsed = []
    for r in readings:
        ts = parse_ts(r.get("ts"))
        pct = r.get("used_percent")
        if ts is None or pct is None:
            continue
        parsed.append((ts, float(pct), r.get("resets_at")))
    parsed.sort(key=lambda t: t[0])
    intervals: list[tuple[datetime, datetime]] = []
    blocked_start: datetime | None = None
    blocked_reset: float | None = None
    for ts, pct, resets_at in parsed:
        if pct >= 100:
            if blocked_start is None:
                blocked_start = ts
                blocked_reset = resets_at
            elif resets_at is not None:
                blocked_reset = resets_at if blocked_reset is None else min(blocked_reset, resets_at)
        else:
            if blocked_start is not None:
                end = ts
                if blocked_reset is not None:
                    reset_dt = datetime.fromtimestamp(blocked_reset, tz=UTC)
                    end = min(end, reset_dt) if reset_dt > blocked_start else end
                intervals.append((blocked_start, end))
                blocked_start = None
                blocked_reset = None
    if blocked_start is not None:
        end = datetime.fromtimestamp(blocked_reset, tz=UTC) if blocked_reset is not None else parsed[-1][0]
        if end < blocked_start:
            end = blocked_start
        intervals.append((blocked_start, end))
    return intervals


def overlap_minutes(intervals: list[tuple[datetime, datetime]], start: datetime, end: datetime) -> float:
    total = 0.0
    for a, b in intervals:
        lo = max(a, start)
        hi = min(b, end)
        if hi > lo:
            total += (hi - lo).total_seconds() / 60.0
    return total


@dataclass
class VendorWeek:
    host: str
    label: str
    subscription_usd: float
    api_equivalent_usd: float
    priced_totals: dict = field(default_factory=dict)
    unpriced_tokens_by_model: dict = field(default_factory=dict)
    sessions_seen: int = 0
    dates_seen: list = field(default_factory=list)
    gap_dates: list = field(default_factory=list)
    coverage_complete: bool = True
    blocked_minutes: float | None = None  # Claude keeps a latest reading, not history.


def _dates_between(start: date, end: date) -> list[str]:
    out = []
    d = start
    while d <= end:
        out.append(d.isoformat())
        d += timedelta(days=1)
    return out


def build_vendor_week(host: str, iso_year: int, iso_week: int, rows: list[dict],
                       rate_rows: list[dict], prices: dict, today_et: date) -> VendorWeek:
    info = VENDOR_INFO[host]
    label = info["label"]
    sub = prices.get("subscriptions", {}).get(info["subscription_key"], {})
    subscription_usd = float(sub.get("weekly_usd") or 0.0)

    api_equivalent = 0.0
    priced_totals: dict[str, float] = {k: 0.0 for k in ("input", "cache_write", "cache_write_5m", "cache_write_1h", "cache_read", "output")}
    unpriced: dict[str, dict] = {}
    sessions: set[str] = set()
    dates_seen: set[str] = set()
    for row in rows:
        sessions.add(row.get("session_id") or "")
        dates_seen.add(row.get("date_et") or "")
        cost, tokens = price_usage_row(row, prices)
        if cost is None:
            bucket = unpriced.setdefault(row.get("model") or "unset", {k: 0 for k in priced_totals})
            for k in priced_totals:
                value = tokens.get(k, 0) if isinstance(tokens, dict) else 0
                if type(value) is int and value >= 0:
                    bucket[k] += value
        else:
            api_equivalent += cost
            for k in priced_totals:
                priced_totals[k] += tokens.get(k, 0) or 0

    monday, sunday = week_bounds_et(iso_year, iso_week)
    week_end_clamp = min(sunday, today_et)
    expected = [d for d in _dates_between(monday, week_end_clamp)]
    gap_dates = [d for d in expected if d not in dates_seen] if dates_seen else []
    coverage_complete = len(gap_dates) == 0

    blocked_minutes = None
    if host == "codex":
        start_utc, end_utc = week_bounds_utc(iso_year, iso_week)
        intervals = compute_blocked_intervals(rate_rows)
        blocked_minutes = overlap_minutes(intervals, start_utc, end_utc)

    return VendorWeek(
        host=host, label=label, subscription_usd=subscription_usd, api_equivalent_usd=api_equivalent,
        priced_totals=priced_totals, unpriced_tokens_by_model=unpriced, sessions_seen=len(sessions),
        dates_seen=sorted(d for d in dates_seen if d), gap_dates=gap_dates,
        coverage_complete=coverage_complete, blocked_minutes=blocked_minutes,
    )


def build_weekly_reports(usage_rows: list[dict], rate_rows: list[dict], prices: dict,
                          today_et: date | None = None,
                          frontier_path: Path = FRONTIER_MODELS_PATH,
                          routing_rows: list[dict] | None = None,
                          dispatch_rows: list[dict] | None = None,
                          epochs_path: Path = ROUTER_EPOCHS_PATH,
                          outcome_rows: list[dict] | None = None) -> list[dict]:
    """One report dict per ISO week seen in either the usage rows or the codex rate-limit
    readings, each holding a VendorWeek per vendor that had any signal that week."""
    today_et = today_et or datetime.now(tz=ET_ZONE).date()
    frontier_models = json.loads(frontier_path.read_text(encoding="utf-8"))
    epochs = load_router_epochs(epochs_path)
    week_keys: set[tuple[int, int]] = set()
    rows_by_week_host: dict[tuple[int, int, str], list[dict]] = {}
    routing_by_week: dict[tuple[int, int], list[dict]] = {}
    transcript_rows = [row for row in routing_rows or [] if row.get("kind") == "routing"]
    week_keys.update(iso_week_of(row["date_et"]) for row in transcript_rows)
    for row in outcome_rows or []:
        date_et = outcome_date_et(row)
        if date_et:
            week_keys.add(iso_week_of(date_et))
    for row in dispatch_rows or []:
        week_keys.add(iso_week_of(row['date_et']))
    for row in routing_rows or []:
        if row.get("kind") == "routing" and row.get("host") == "claude":
            wk = iso_week_of(row["date_et"])
            week_keys.add(wk)
            routing_by_week.setdefault(wk, []).append(row)
    for row in usage_rows:
        d = row.get("date_et")
        if not d:
            continue
        wk = iso_week_of(d)
        week_keys.add(wk)
        rows_by_week_host.setdefault((*wk, row.get("host")), []).append(row)

    rate_by_week: dict[tuple[int, int], list[dict]] = {}
    for r in rate_rows:
        ts = parse_ts(r.get("ts"))
        if ts is None:
            continue
        d_et = ts.astimezone(ET_ZONE).date()
        wk = (d_et.isocalendar()[0], d_et.isocalendar()[1])
        week_keys.add(wk)
        rate_by_week.setdefault(wk, []).append(r)

    reports = []
    for (iso_year, iso_week) in sorted(week_keys):
        vendors = {}
        for host in ("claude", "codex"):
            rows = rows_by_week_host.get((iso_year, iso_week, host), [])
            rate_rows_for_week = rate_by_week.get((iso_year, iso_week), []) if host == "codex" else []
            if not rows and not rate_rows_for_week:
                continue
            vendors[host] = build_vendor_week(host, iso_year, iso_week, rows, rate_rows_for_week, prices, today_et)
        task_summary = routing_by_task(outcome_rows or [], transcript_rows, iso_year, iso_week)
        if (not vendors and not routing_by_week.get((iso_year, iso_week)) and not task_summary["transcripts"]
                and not any(outcome_date_et(row) and iso_week_of(outcome_date_et(row)) == (iso_year, iso_week) for row in outcome_rows or [])
                and not any(iso_week_of(row['date_et']) == (iso_year, iso_week) for row in dispatch_rows or [])):
            continue
        work: dict[str, dict] = {}
        frontier_sessions: set[tuple[str, str]] = set()
        frontier_ids: set[str] = set()
        frontier_cost = 0.0
        for host in ("claude", "codex"):
            for row in rows_by_week_host.get((iso_year, iso_week, host), []):
                model = row.get("model") or "unset"
                session = (host, row.get("session_id") or "")
                item = work.setdefault(model, {"model": model, "sessions": set(), "calls": 0,
                                               "api_equivalent_usd": 0.0, "priced": False})
                item["sessions"].add(session)
                item["calls"] += row.get("calls") or 0
                cost, _ = price_usage_row(row, prices)
                if cost is not None:
                    item["api_equivalent_usd"] += cost
                    item["priced"] = True
                is_frontier = (model in frontier_models.get("codex_models", []) if host == "codex"
                               else any(fnmatchcase(model, pattern) for pattern in frontier_models.get("claude_patterns", [])))
                if is_frontier:
                    frontier_ids.add(model)
                    frontier_sessions.add(session)
                    if cost is not None:
                        frontier_cost += cost
        priced_total = sum(item["api_equivalent_usd"] for item in work.values() if item["priced"])
        work_by_model = [
            {"model": item["model"], "sessions": len(item["sessions"]), "calls": item["calls"],
             "api_equivalent_usd": item["api_equivalent_usd"] if item["priced"] else None,
             "share_pct": 100 * item["api_equivalent_usd"] / priced_total if item["priced"] and priced_total else None}
            for item in work.values()
        ]
        work_by_model.sort(key=lambda item: (item["api_equivalent_usd"] is None,
                                              -(item["api_equivalent_usd"] or 0), item["model"]))
        reports.append({"iso_year": iso_year, "iso_week": iso_week, "label": week_label(iso_year, iso_week),
                        "vendors": vendors, "work_by_model": work_by_model,
                        "historical": (iso_year, iso_week) != tuple(today_et.isocalendar())[:2],
                        "routing_by_task": task_summary,
                        "routing": summarize_routing(routing_by_week.get((iso_year, iso_week), [])),
                        "router_version": router_version_for_week(epochs, iso_year, iso_week,
                            routing_by_week.get((iso_year, iso_week), [])),
                        'difficulty_dispatches': difficulty_split(dispatch_rows or [], iso_year, iso_week),
                        "frontier": {"api_equivalent_usd": frontier_cost, "sessions": len(frontier_sessions),
                                     "model_ids": sorted(frontier_ids)}})
    return reports


def fmt_usd(v: float) -> str:
    return f"${v:,.2f}"


def fmt_tok(n: float) -> str:
    n = int(n)
    if n >= 1_000_000:
        return f"{n / 1_000_000:.2f}M"
    if n >= 1_000:
        return f"{n / 1_000:.1f}K"
    return str(n)


def spend_reading_stale_hours(state_dir: Path) -> float:
    """The bench's spend_reading_stale_hours: state catalog first, then the shipped config."""
    for path in (state_dir / "bench" / "judge-config.json", BENCH_CONFIG_PATH):
        config = _load_json_object(path)
        value = config.get("spend_reading_stale_hours") if isinstance(config, dict) else None
        if type(value) in (int, float) and value > 0:
            return float(value)
    return 6.0


def weekly_reading_problem(reading: object, now: datetime) -> str | None:
    """Why a saved reading cannot stand for the current weekly window, or None when it can."""
    if not isinstance(reading, dict):
        return "malformed"
    used = reading.get("used_percent")
    if type(used) not in (int, float) or not math.isfinite(used) or used < 0:
        return "malformed percent"
    observed = parse_ts(reading.get("observed_at_utc"))
    resets = parse_ts(reading.get("resets_at_utc"))
    if observed is None or resets is None:
        return "unknown or malformed timestamp"
    window = reading.get("window_minutes")
    if window is not None and window != WEEKLY_MINUTES:
        return f"wrong window ({window} minutes)"
    if observed > now + CLOCK_SKEW:
        return "observed time is in the future"
    if resets <= now:
        return "its window has already reset"
    if resets - observed > timedelta(minutes=WEEKLY_MINUTES) + CLOCK_SKEW:
        return "wrong window (resets more than a week after it was read)"
    return None


def usage_result(reading: dict | None, problems: list[str], now: datetime, stale_hours: float,
                 refresh_failed: bool, missing: str) -> dict:
    if reading is None:
        reason = "; ".join(problems) or missing
        if refresh_failed:
            reason += "; refresh failed"
        return {"status": "unavailable", "reason": reason}
    age = (now - parse_ts(reading["observed_at_utc"])).total_seconds() / 3600
    stale = refresh_failed or age > stale_hours
    return {**reading, "status": "stale" if stale else "current", "age_hours": max(age, 0.0),
            "refresh_failed": refresh_failed}


def load_claude_usage(state_dir: Path, now: datetime | None = None, stale_hours: float | None = None,
                      refresh_failed: bool = False) -> dict:
    now = now or datetime.now(tz=UTC)
    stale_hours = stale_hours if stale_hours is not None else spend_reading_stale_hours(state_dir)
    path = state_dir / "claude-usage.json"
    if not path.is_file():
        return usage_result(None, [], now, stale_hours, refresh_failed, "no Claude usage reading yet")
    reading = _load_json_object(path)
    problem = weekly_reading_problem(reading, now)
    return usage_result(None if problem else reading, [f"claude-usage.json: {problem}"] if problem else [],
                        now, stale_hours, refresh_failed, "no Claude usage reading yet")


def format_usage_time_et(value: str) -> str:
    at = parse_ts(value).astimezone(ET_ZONE)
    return f"{at:%b} {at.day}, {at.hour % 12 or 12}:{at:%M %p} ET"


def used_left(percent: float) -> str:
    """'X% used / Y% left', with left clamped at 0 so an over-limit reading never shows negative."""
    used = float(percent)
    return f"{used:g}% used / {max(0.0, 100.0 - used):g}% left"


def reading_label(reading: dict) -> str:
    """A stale value leads with its label so it can never read as current."""
    if reading.get("status") != "stale":
        return ""
    return f"STALE ({reading['age_hours']:.1f} hours old{', refresh failed' if reading.get('refresh_failed') else ''}): "


def reading_provenance(reading: dict) -> str:
    age = f", {reading['age_hours']:.1f} hours old" if "age_hours" in reading else ""
    return f"; source {reading.get('source') or 'unknown'}{age}"


def render_claude_usage(reading: dict | None) -> str:
    if not reading:
        return "Claude usage: no Claude usage reading yet"
    if reading.get("status") == "unavailable":
        return f"Claude usage: unavailable ({reading['reason']})"
    line = (f"{reading_label(reading)}Claude weekly usage: {used_left(reading['used_percent'])} at "
            f"{format_usage_time_et(reading['observed_at_utc'])}, resets "
            f"{format_usage_time_et(reading['resets_at_utc'])}")
    if reading.get("session_percent") is not None:
        line += f"; 5-hour window {used_left(reading['session_percent'])}"
    return line + reading_provenance(reading)


def load_codex_usage(state_dir: Path, now: datetime | None = None, stale_hours: float | None = None,
                     refresh_failed: bool = False) -> dict:
    """Newest valid Codex weekly reading: the router's live check or a bench app-server snapshot.

    codex-live.json holds the fullest window, which can be the five-hour one, and does not say
    which. It counts as weekly only when its reset is too far off for five hours, or matches
    the weekly snapshot saved beside it.
    """
    now = now or datetime.now(tz=UTC)
    stale_hours = stale_hours if stale_hours is not None else spend_reading_stale_hours(state_dir)
    weekly = _load_json_object(state_dir / "readings" / "codex-appserver.json")
    weekly_reset = parse_ts(weekly.get("resets_at_utc")) if isinstance(weekly, dict) else None
    best = None
    problems: list[str] = []
    for name in ("codex-live.json", "codex-appserver.json"):
        path = state_dir / "readings" / name
        if not path.is_file():
            continue
        reading = _load_json_object(path)
        problem = weekly_reading_problem(reading, now)
        if not problem and name == "codex-live.json" and "window_minutes" not in reading:
            resets = parse_ts(reading["resets_at_utc"])
            matches_weekly = weekly_reset is not None and abs(resets - weekly_reset) <= timedelta(minutes=1)
            near = resets - parse_ts(reading["observed_at_utc"]) <= timedelta(minutes=FIVE_HOUR_MINUTES)
            if near and not matches_weekly:
                problem = "window not stated and may be the five-hour limit"
        if problem:
            problems.append(f"{name}: {problem}")
        elif best is None or parse_ts(reading["observed_at_utc"]) > parse_ts(best["observed_at_utc"]):
            best = reading
    return usage_result(best, problems, now, stale_hours, refresh_failed, "no Codex usage reading yet")


def render_codex_usage(reading: dict | None) -> str:
    if not reading:
        return "Codex usage: no Codex usage reading yet"
    if reading.get("status") == "unavailable":
        return f"Codex usage: unavailable ({reading['reason']})"
    return (f"{reading_label(reading)}Codex weekly usage: {used_left(reading['used_percent'])} at "
            f"{format_usage_time_et(reading['observed_at_utc'])}, resets "
            f"{format_usage_time_et(reading['resets_at_utc'])}{reading_provenance(reading)}")


def current_reading_text(report: dict, text: str) -> str:
    """A past week's report shows today's quota, so it says so."""
    return f"Current reading, not from this past week: {text}" if report.get("historical") else text


CLAUDE_BLOCKED_NOTE = "Claude blocked-minutes are not computed; sampled quota history cannot establish continuous blocked time. Use quota_history.py --events for reset context (causes unknown)."


def load_quota_reset_context(state_dir: Path, now: datetime | None = None) -> str:
    """Current ET week only; counts describe recorded evidence, never reset cause or duration."""
    now = now or datetime.now(tz=UTC)
    year, week, _ = now.astimezone(ET_ZONE).isocalendar()
    start, _ = week_bounds_utc(year, week)
    prefix = f"Quota history, current ET week {week_label(year, week)}: "
    caveat = "Causes unknown; observation gaps can hide extra resets, including across expected deadlines."
    if not (state_dir / "quota-history.sqlite").is_file():
        return prefix + "ledger unavailable. " + caveat
    try:
        events = read_history(state_dir.resolve(), kind="event")
    except (OSError, sqlite3.Error, ValueError):
        return prefix + "ledger unavailable. " + caveat
    parts = []
    for vendor in ("claude", "codex"):
        rows = [e for e in events if e.get("vendor") == vendor
                and (at := parse_ts(e.get("interval_end_utc"))) is not None and start <= at <= now]
        drops = [e for e in rows if e.get("kind") in ("unexpected_drop", "unexpected_drop_deadline_change")]
        changed = sum(e.get("kind") == "unexpected_drop_deadline_change" for e in drops)
        schedules = sum(e.get("kind") == "schedule_change" for e in rows)
        ambiguous = sum(e.get("kind") == "scheduled_consistent" for e in rows)
        parts.append(f"{vendor.capitalize()}: {len(drops)} unexpected drops ({changed} with deadline changes), "
                     f"{schedules} deadline-only changes, {ambiguous} deadline-spanning drops")
    return prefix + "; ".join(parts) + ". Recorded events only. " + caveat


def difficulty_dispatches(state_dir: Path) -> list[dict]:
    """Read wrapper provenance indexed by the existing outcome collector."""
    dispatches, seen = [], set()
    for row in load_outcomes(state_dir / 'outcomes.jsonl'):
        path = row.get('provenance_path')
        if not isinstance(path, str) or path in seen:
            continue
        seen.add(path)
        provenance = _load_json_object(Path(path))
        if not isinstance(provenance, dict) or provenance.get('preflight'):
            continue
        difficulty = provenance.get('difficulty')
        if difficulty not in {'standard', 'hard'}:
            continue
        at = provenance.get('dispatched_at_utc') or row.get('at')
        try:
            date_et = datetime.fromisoformat(at.replace('Z', '+00:00')).astimezone(ET_ZONE).date().isoformat()
        except (ValueError, TypeError, AttributeError):
            continue
        dispatches.append({'date_et': date_et, 'difficulty': difficulty,
                           'workstation': provenance.get('workstation') or row.get('workstation', 'unknown')})
    return dispatches


def difficulty_split(rows: list[dict], iso_year: int, iso_week: int) -> list[dict]:
    stations: dict[str, dict] = {}
    for row in rows:
        if iso_week_of(row['date_et']) != (iso_year, iso_week):
            continue
        station = row['workstation']
        counts = stations.setdefault(station, {'workstation': station, 'standard': 0, 'hard': 0})
        counts[row['difficulty']] += 1
    return [stations[key] for key in sorted(stations)]


def normalize_usage(usage: object) -> dict | None:
    """Tokens from one dispatch's usage: a snake_case Codex object, a camelCase Claude modelUsage
    object, or a list when several models report. Anything missing stays unknown, never zero."""
    if isinstance(usage, list):
        parts = [normalize_usage(item) for item in usage]
        if not parts or any(part is None for part in parts):
            return None
        return {key: sum(part[key] for part in parts) for key in parts[0]}
    if not isinstance(usage, dict):
        return None
    tokens = {"input": usage.get("input_tokens", usage.get("inputTokens")),
              "output": usage.get("output_tokens", usage.get("outputTokens"))}
    if any(type(value) is not int or value < 0 for value in tokens.values()):
        return None
    return tokens


def model_vendor(model: str | None) -> str:
    name = (model or "").lower()
    if name.startswith("gpt-"):
        return "codex"
    if "claude" in name or name.split("-")[0] in ("opus", "sonnet", "haiku", "fable"):
        return "claude"
    return "unknown"


def models_match(actual: str, resolved: str) -> bool:
    clean = lambda name: re.sub(r"-\d{8}$", "", re.sub(r"\[[^\]]*\]$", "", name.strip().lower()))
    actual, resolved = clean(actual), clean(resolved)
    return actual == resolved or resolved in actual.split("-")


def outcome_date_et(row: dict) -> str | None:
    at = parse_ts(row.get("started_utc") or row.get("at"))
    return at.astimezone(ET_ZONE).date().isoformat() if at else None


def routing_by_task(outcome_rows: list[dict], transcript_rows: list[dict], iso_year: int, iso_week: int) -> dict:
    """The week's routing headline. Dispatch evidence and transcripts stay separate sources:
    parent sessions, benchmarks and delegated work are never added together, and bench,
    canary, event and legacy rows never enter a dispatch or task count."""
    rows = [row for row in outcome_rows
            if (date_et := outcome_date_et(row)) and iso_week_of(date_et) == (iso_year, iso_week)]
    dispatches = [row for row in rows if row.get("source") == "dispatch" and row.get("dispatch_id")]
    dispatch_ids = {row["dispatch_id"] for row in dispatches}
    # A failed preflight writes a canary and a dispatch-event row for one logical dispatch.
    preflights = {str(row.get("key")).split(":")[0] for row in rows if row.get("source") in ("canary", "dispatch-event")}
    bench = [row for row in rows if row.get("source") == "bench"]
    legacy = [row for row in rows if not row.get("dispatch_id") and row.get("source") not in ("canary", "dispatch-event", "bench")]
    counts = dict.fromkeys(("routed", "mismatched", "unexplained_overrides", "inherited", "refused", "fallbacks", "actual_unknown",
                            "execution_success", "execution_failures", "quality_failures",
                            "infrastructure_failures", "unknown_results"), 0)
    tasks: dict[str, list[dict]] = {}
    for row in dispatches:
        tasks.setdefault(row.get("logical_task_id") or row["dispatch_id"], []).append(row)
        requested, resolved, actual = row.get("requested_model"), row.get("resolved_model"), row.get("actual_model")
        # dispatch.ps1 writes the roster pick as requested_model on every dispatch, a fallback moves
        # resolved_model to the backup pick, and a wait or pin refusal leaves it null; none is an override.
        no_model_ran = not resolved and not actual and row.get("execution_result") != "success"
        if requested and resolved and requested != resolved and not row.get("override_reason") and not row.get("fallback_reason"):
            counts["unexplained_overrides"] += 1
        elif no_model_ran:
            counts["refused"] += 1
        elif not requested and not resolved:
            counts["inherited"] += 1
        else:
            counts["routed"] += 1
        if row.get("fallback_reason"):
            counts["fallbacks"] += 1
        if not actual:
            counts["actual_unknown"] += not no_model_ran
        elif resolved and not row.get("fallback_reason") and not models_match(actual, resolved):
            counts["mismatched"] += 1
        if row.get("independent_acceptance") is False:
            counts["quality_failures"] += 1
        if row.get("failure_category") in INFRASTRUCTURE_FAILURES:
            counts["infrastructure_failures"] += 1
        elif row.get("execution_result") == "failure":
            counts["execution_failures"] += 1
        elif row.get("execution_result") == "success":
            counts["execution_success"] += 1
        else:
            counts["unknown_results"] += 1
    task_rows = []
    verified = accepted = later_attempts = 0
    for task, attempts in sorted(tasks.items()):
        attempts.sort(key=lambda row: (not isinstance(row.get("attempt"), int), row.get("attempt") or 0))
        first, last = attempts[0], attempts[-1]
        later_attempts += len(attempts) - 1
        # Another dispatch's verdict does not score an unknown first attempt.
        has_verifier = first.get("attempt") == 1 and type(first.get("independent_acceptance")) is bool
        first_accepted = first.get("attempt") == 1 and first.get("independent_acceptance") is True
        verified += has_verifier
        accepted += first_accepted
        durations = [row["duration_ms"] for row in attempts if type(row.get("duration_ms")) is int]
        selected = first.get("requested_model") or first.get("resolved_model")
        actual = last.get("actual_model")
        task_rows.append([task[:60], first.get("category") or "unknown",
                          f"{selected or 'unknown'} ({model_vendor(selected)})",
                          f"{actual or 'unknown'} ({model_vendor(actual)})", str(len(attempts)),
                          ("accepted" if first_accepted else "not accepted") if has_verifier else "no verifier",
                          last.get("execution_result") or "unknown",
                          f"{sum(durations) / 1000:.0f}s" if durations else "unknown"])
    delegated_usage = [normalize_usage(row.get("usage")) for row in dispatches]
    bench_usage = [normalize_usage(row.get("usage")) for row in bench]
    transcripts: dict[str, dict] = {}
    for row in transcript_rows:
        if iso_week_of(row["date_et"]) == (iso_year, iso_week):
            total = transcripts.setdefault(row.get("host") or "unknown", {key: 0 for key in TRANSCRIPT_COUNTS})
            for key in TRANSCRIPT_COUNTS:
                total[key] += row.get(key) or 0
    return {**counts, "tasks": task_rows, "verified_tasks": verified, "first_attempt_accepted": accepted,
            "unverified_tasks": len(tasks) - verified, "later_attempts": later_attempts,
            "failed_preflights": len(preflights - dispatch_ids), "legacy_rows": len(legacy),
            "bench_rows": len(bench), "transcripts": transcripts,
            "delegated_tokens": sum(sum(usage.values()) for usage in delegated_usage if usage),
            "delegated_usage_unknown": delegated_usage.count(None),
            "bench_tokens": sum(sum(usage.values()) for usage in bench_usage if usage),
            "bench_usage_unknown": bench_usage.count(None)}


def routing_verdict(summary: dict) -> str:
    """Plain reading of the transcript counts. There is no routed-share target; zero violations alone is never
    success. Dispatch evidence is a separate source, stated on its own line and never merged into this comparison."""
    totals = summary["transcripts"].values()
    delegations = sum(item["delegations"] for item in totals)
    routed = sum(item["routed"] for item in totals)
    violations = sum(item["native_executed"] + item["direct_executed"] for item in totals)
    if not routed:
        lower_bound = f"Transcript routed delegation count: {routed} (a lower bound); see the Dispatch evidence line below"
        return (f"{lower_bound}; a count of zero violations is not evidence of success."
                if not violations else f"{lower_bound}; {violations} native or direct call(s) ran outside dispatch.ps1.")
    if violations:
        return f"{violations} native or direct call(s) ran outside dispatch.ps1; the guard was off or absent for them."
    if routed < delegations:
        return f"No executed violations were observed, but only {routed} of {delegations} observed delegations were routed; that is not success on its own."
    return f"All {delegations} observed delegations were routed, within the partial coverage noted below."


def routing_headline_lines(report: dict) -> list[str]:
    summary = report["routing_by_task"]
    totals = summary["transcripts"]
    def total(key: str) -> int:
        return sum(item.get(key, 0) for item in totals.values())
    lines = [routing_verdict(summary),
             f"Dispatch evidence: {summary['routed']} routed, {summary['mismatched']} mismatched, "
             f"{summary['unexplained_overrides']} unexplained overrides, {summary['inherited']} inherited, {summary['refused']} refused with no model run, "
             f"{summary['fallbacks']} fallbacks, {summary['actual_unknown']} with actual model unknown; "
             f"{summary['failed_preflights']} failed preflights; {summary['legacy_rows']} legacy rows without a dispatch id, never counted as routed.",
             f"Transcripts: {total('routed')} routed of {total('delegations')} delegations; native attempts denied "
             f"{total('native_denied')}, native calls executed {total('native_executed')} (guard off or absent; never routed), "
             f"native result unknown {total('native_unknown')}; direct launches denied {total('direct_denied')}, "
             f"executed {total('direct_executed')}, unknown {total('direct_unknown')}; Workflow calls {total('workflow_calls')} "
             f"(inner agents not measured); Codex spawn_agent {total('spawn_agent')}; Codex shell calls read "
             f"{total('shell_calls_read')}, unmeasured {total('shell_calls_unmeasured')} (a launch inside one would not be counted).",
             f"First attempt independently accepted: {summary['first_attempt_accepted']} of {summary['verified_tasks']} "
             f"tasks with a verifier result; {summary['unverified_tasks']} tasks unverified; "
             f"{summary['later_attempts']} later attempts.",
             f"Failures: {summary['execution_failures']} execution, {summary['quality_failures']} quality, "
             f"{summary['infrastructure_failures']} infrastructure; {summary['unknown_results']} with no result yet "
             f"(unknown); {summary['execution_success']} executed successfully, which is not acceptance.",
             f"Delegated productive work: {len(summary['tasks'])} tasks, {fmt_tok(summary['delegated_tokens'])} known tokens, "
             f"{summary['delegated_usage_unknown']} dispatches with unknown usage. Benchmark overhead: {summary['bench_rows']} rows, "
             f"{fmt_tok(summary['bench_tokens'])} known tokens, {summary['bench_usage_unknown']} with unknown usage.",
             "Parent and interactive usage is the per-vendor observed usage below. Transcripts cannot yet tell a parent session "
             "from a worker a wrapper launched, so those totals include workers and are not parent-only."]
    lines.append(current_reading_text(report, render_claude_usage(report.get("claude_usage"))))
    lines.append(current_reading_text(report, render_codex_usage(report.get("codex_usage"))))
    gaps = [f"{vw.label} missing {', '.join(vw.gap_dates)}" for vw in report["vendors"].values() if vw.gap_dates]
    lines.append("Transcript counts are partial observed coverage: only this Windows machine's logs are swept, so Mac "
                 "sessions, delegation outside tool calls, and launches holding the command in shell variables are missing" + (f"; host gaps: {'; '.join(gaps)}." if gaps else "."))
    return lines


TASK_TABLE_HEADERS = ["Task", "Category", "Selected (vendor)", "Actual (vendor)", "Attempts", "First attempt", "Execution", "Duration"]


def routing_tables(report: dict) -> list[tuple[str, list[str], list[list[str]]]]:
    routing = report.get("routing", {})
    stations = []
    for item in routing.get("workstations", []):
        pct = f"{100 * item['routed'] / item['delegations']:.1f}%" if item["delegations"] else "n/a"
        stations.append([item["workstation"], str(item["sessions"]), str(item["delegations"]),
                         str(item["routed"]), str(item["unrouted"]), pct])
    distribution = [[item["axis"], item["name"], str(item["delegations"])]
                    for item in routing.get("distribution", [])]
    return [("Routing compliance by workstation (Claude sessions)",
             ["Workstation", "Sessions", "Delegations", "Routed", "Unrouted", "Routed share"], stations),
            ("Delegations by category and job", ["Axis", "Name", "Delegations"], distribution)] + ([
            ("Routing compliance before/after latest epoch (ET day)",
             ["Period", "Delegations", "Routed", "Unrouted", "Routed share"], report["router_version"]["split"])]
             if report.get("router_version", {}).get("split") else []) + ([
            ("Difficulty dispatches by workstation (wrappers)", ["Workstation", "Standard", "Hard"],
             [[item['workstation'], str(item['standard']), str(item['hard'])] for item in report.get('difficulty_dispatches', [])])] if report.get('difficulty_dispatches') else [])


def render_routing_line(report: dict) -> str:
    prefix = "Routing rule (Claude sessions)"
    start = date(2026, 9, 30)
    if (report["iso_year"], report["iso_week"]) == start.isocalendar()[:2]:
        prefix += f" (rule started {start:%a %b} {start.day})"
    items = report.get("routing", {}).get("workstations", [])
    if not items:
        return prefix + ": no routing data"
    total = sum(item["delegations"] for item in items)
    routed = sum(item["routed"] for item in items)
    if not total:
        return prefix + ": 0 delegations recorded last week"
    line = f"{prefix}: {100 * routed / total:.0f}% of {total} delegations were routed last week"
    worst = max(items, key=lambda item: item["unrouted"])
    if worst["unrouted"]:
        line += f"; most unrouted work came from {worst['workstation']} ({worst['unrouted']})"
    return line + "."


def render_markdown(report: dict) -> str:
    lines = [f"# Model-router weekly cost report - {report['label']}", ""]
    if report.get("quota_reset_context"):
        lines.extend([report["quota_reset_context"], ""])
    if report.get("routing_by_task"):
        lines.extend(["## Routing by task", ""])
        lines.extend(f"- {line}" for line in routing_headline_lines(report))
        lines.append("")
        if report["routing_by_task"]["tasks"]:
            lines.extend(["| " + " | ".join(TASK_TABLE_HEADERS) + " |", "| " + " | ".join("---" for _ in TASK_TABLE_HEADERS) + " |"])
            lines.extend("| " + " | ".join(cell.replace("|", "\\|") for cell in row) + " |" for row in report["routing_by_task"]["tasks"])
            lines.append("")
    lines.extend(["## Router version", ""])
    lines.extend(report.get("router_version", {"lines": ["Router epochs unavailable."]})["lines"])
    lines.append("")
    lines.append("Subscription vs API-equivalent cost of observed usage, priced at published vendor list rates. "
                  "This total reflects only the sessions found in the swept logs; it is never presented as a "
                  "certified full-account spend figure.")
    lines.append("")
    for host in ("claude", "codex"):
        vw = report["vendors"].get(host)
        if not vw:
            continue
        lines.append(f"## {vw.label}")
        lines.append("")
        lines.append(f"- Subscription cost this week: {fmt_usd(vw.subscription_usd)}")
        lines.append(f"- API-equivalent cost of observed usage: {fmt_usd(vw.api_equivalent_usd)}")
        diff = vw.subscription_usd - vw.api_equivalent_usd
        verdict = "subscription ahead" if diff >= 0 else "API-equivalent exceeds subscription"
        lines.append(f"- Delta: {fmt_usd(abs(diff))} ({verdict})")
        if vw.unpriced_tokens_by_model:
            lines.append("- Unpriced usage (missing confirmed price or incomplete usage data; excluded from the total above):")
            for model, tok in sorted(vw.unpriced_tokens_by_model.items()):
                total_tok = sum(tok.values())
                lines.append(f"  - {model}: {fmt_tok(total_tok)} tokens")
        else:
            lines.append("- Unpriced usage: none")
        cov = f"{len(vw.dates_seen)} of {len(vw.dates_seen) + len(vw.gap_dates)} expected ET day(s) covered"
        lines.append(f"- Coverage: sessions={vw.sessions_seen}; {cov}; sources=usage-all-sessions.jsonl ({host})")
        if vw.gap_dates:
            lines.append(f"  - Gap: no sessions recorded for {', '.join(vw.gap_dates)} (incomplete week; total above is partial, not full spend)")
        if host == "codex":
            if vw.blocked_minutes is None:
                lines.append("- Blocked time (quota at 100%): no limit data available")
            else:
                lines.append(f"- Blocked time (quota at 100%): {vw.blocked_minutes:.1f} minutes; no dollar figure is invented for blocked work")
            lines.append("- " + current_reading_text(report, render_codex_usage(report.get("codex_usage"))))
        else:
            lines.append("- " + current_reading_text(report, render_claude_usage(report.get("claude_usage"))))
            lines.append("- " + CLAUDE_BLOCKED_NOTE)
        lines.append("")
    lines.extend(["## Work by model", ""])
    for item in report["work_by_model"]:
        cost = fmt_usd(item["api_equivalent_usd"]) if item["api_equivalent_usd"] is not None else "unpriced"
        share = f"{item['share_pct']:.1f}%" if item["share_pct"] is not None else "n/a"
        lines.append(f"- {item['model']}: {item['sessions']} sessions, {item['calls']} calls, "
                     f"{cost} API-equivalent, {share} of priced cost")
    frontier = report["frontier"]
    if frontier["model_ids"]:
        lines.append(f"Frontier models used: {', '.join(frontier['model_ids'])}, "
                     f"{fmt_usd(frontier['api_equivalent_usd'])} API-equivalent across {frontier['sessions']} sessions")
    else:
        lines.append("Frontier models: none this week")
    lines.append("")
    for title, headers, rows in routing_tables(report):
        lines.extend([f"## {title}", "", "| " + " | ".join(headers) + " |",
                      "| " + " | ".join("---" for _ in headers) + " |"])
        lines.extend("| " + " | ".join(cell.replace("|", "\\|") for cell in row) + " |" for row in rows)
        if not rows:
            lines.append("No routing data.")
        lines.append("")
    return "\n".join(lines) + "\n"


def render_html(report: dict) -> str:
    top = max([1.0] + [vw.subscription_usd for vw in report["vendors"].values()]
              + [vw.api_equivalent_usd for vw in report["vendors"].values()])

    def bar(v: float, cls: str) -> str:
        pct = 0 if top <= 0 else max(1, int(100 * v / top))
        return f"<div class='bar'><i class='{cls}' style='width:{pct}%'></i><span>{html.escape(fmt_usd(v))}</span></div>"

    cards = []
    for host in ("claude", "codex"):
        vw = report["vendors"].get(host)
        if not vw:
            continue
        unpriced_html = "".join(
            f"<li>{html.escape(m)}: {fmt_tok(sum(t.values()))} tokens</li>"
            for m, t in sorted(vw.unpriced_tokens_by_model.items())
        ) or "<li>none</li>"
        gap_html = (f"<p class='gap'>Gap: no sessions for {html.escape(', '.join(vw.gap_dates))} "
                    f"(partial week, not full spend)</p>") if vw.gap_dates else ""
        if host == "codex":
            blocked_html = (f"<p>Blocked time (quota at 100%): {vw.blocked_minutes:.1f} min; no dollar figure invented</p>"
                             if vw.blocked_minutes is not None else "<p>Blocked time: no limit data available</p>")
            blocked_html += f"<p>{html.escape(current_reading_text(report, render_codex_usage(report.get('codex_usage'))))}</p>"
        else:
            blocked_html = (f"<p>{html.escape(current_reading_text(report, render_claude_usage(report.get('claude_usage'))))}</p>"
                            f"<p>{CLAUDE_BLOCKED_NOTE}</p>")
        cards.append(f"""<div class="card"><h2>{html.escape(vw.label)}</h2>
{bar(vw.subscription_usd, 'sub')}<div class='label'>Subscription (this week)</div>
{bar(vw.api_equivalent_usd, 'api')}<div class='label'>API-equivalent (observed usage)</div>
<p>Coverage: sessions={vw.sessions_seen}; {len(vw.dates_seen)} of {len(vw.dates_seen) + len(vw.gap_dates)} expected ET day(s)</p>
{gap_html}
{blocked_html}
<p>Unpriced usage (missing confirmed price or incomplete usage data; excluded from total):</p><ul>{unpriced_html}</ul>
</div>""")

    model_rows = []
    for item in report["work_by_model"]:
        cost = fmt_usd(item["api_equivalent_usd"]) if item["api_equivalent_usd"] is not None else "unpriced"
        share = f"{item['share_pct']:.1f}%" if item["share_pct"] is not None else "n/a"
        model_rows.append(f"<li>{html.escape(item['model'])}: {item['sessions']} sessions, {item['calls']} calls, "
                          f"{cost} API-equivalent, {share} of priced cost</li>")
    frontier = report["frontier"]
    if frontier["model_ids"]:
        ids = html.escape(", ".join(frontier["model_ids"]))
        frontier_line = (f"Frontier models used: {ids}, {fmt_usd(frontier['api_equivalent_usd'])} "
                         f"API-equivalent across {frontier['sessions']} sessions")
    else:
        frontier_line = "Frontier models: none this week"

    routing_html = ""
    if report.get("routing_by_task"):
        task_table = ""
        if report["routing_by_task"]["tasks"]:
            heading = "".join(f"<th>{html.escape(cell)}</th>" for cell in TASK_TABLE_HEADERS)
            body = "".join("<tr>" + "".join(f"<td>{html.escape(cell)}</td>" for cell in row) + "</tr>"
                           for row in report["routing_by_task"]["tasks"])
            task_table = f"<table><thead><tr>{heading}</tr></thead><tbody>{body}</tbody></table>"
        routing_html = ("<section><h2>Routing by task</h2>"
                        + "".join(f"<p>{html.escape(line)}</p>" for line in routing_headline_lines(report))
                        + task_table + "</section>")

    tables = []
    for title, headers, rows in routing_tables(report):
        heading = "".join(f"<th>{html.escape(cell)}</th>" for cell in headers)
        body = "".join("<tr>" + "".join(f"<td>{html.escape(cell)}</td>" for cell in row) + "</tr>" for row in rows)
        tables.append(f"<section><h2>{title}</h2><table><thead><tr>{heading}</tr></thead><tbody>{body}</tbody></table>"
                      + ("" if rows else "<p>No routing data.</p>") + "</section>")
    return f"""<!doctype html><html lang="en"><head><meta charset="utf-8">
<title>Model-router cost report {html.escape(report['label'])}</title>
<meta name="viewport" content="width=device-width,initial-scale=1">
<style>
:root {{ --bg:#fff; --fg:#1b2430; --muted:#5b6775; --card:#f6f8fa; --sub:#2d5d8a; --api:#8a2a21; --border:#d9dee5; }}
@media (prefers-color-scheme: dark) {{ :root {{ --bg:#14181d; --fg:#e7ebf0; --muted:#9aa5b1; --card:#1d2329; --border:#2b333b; }} }}
body{{font:14px/1.5 "Myriad Pro","Segoe UI",system-ui,sans-serif;margin:24px;color:var(--fg);background:var(--bg)}}
h1{{font-size:20px;margin:0 0 12px}} h2{{font-size:16px;margin:0 0 10px}}
.card{{background:var(--card);border:1px solid var(--border);border-radius:4px;padding:16px;margin-bottom:16px;max-width:640px}}
.bar{{background:var(--border);height:16px;border-radius:2px;position:relative;margin:4px 0}}
.bar i{{display:block;height:16px;border-radius:2px}} .bar i.sub{{background:var(--sub)}} .bar i.api{{background:var(--api)}}
.bar span{{position:absolute;left:6px;top:0;font-size:12px;line-height:16px;color:var(--fg)}}
.label{{color:var(--muted);font-size:12px;margin-bottom:8px}} .gap{{color:var(--api)}}
p{{margin:6px 0}} ul{{margin:4px 0 8px 18px;padding:0}}
</style></head><body>
<h1>Model-router weekly cost report - {html.escape(report['label'])}</h1>
<p>{html.escape(report.get('quota_reset_context', ''))}</p>
{routing_html}
<section><h2>Router version</h2>{''.join('<p>' + html.escape(line) + '</p>' for line in report.get('router_version', {'lines': ['Router epochs unavailable.']})['lines'])}</section>
<p class='label'>Subscription vs API-equivalent cost, priced at published vendor list rates. Reflects only sessions found in the swept logs -- never a certified full-account total.</p>
{''.join(cards)}
<section><h2>Work by model</h2><ul>{''.join(model_rows)}</ul><p>{frontier_line}</p></section>
{''.join(tables)}
</body></html>"""


FRIENDLY_MODEL_NAMES = {
    "gpt-6-sol": "GPT-6 Sol",
    "gpt-6-luna": "GPT-6 Luna",
    "gpt-6-astra": "GPT-6 Astra",
    "gpt-image-2": "gpt-image-2",
    "claude-opus-5-5": "Opus 5.5",
    "claude-sonnet-5": "Sonnet 5",
    "claude-haiku-4-5-20251001": "Haiku 4.5",
    "claude-fable-5-1": "Fable 5.1",
}

ROUTER_JOBS = ("fast", "coder", "deep-thinker", "writer", "illustrator")
DEFAULT_ROSTER_PATH = REPO_ROOT / "references" / "model-router" / "default-roster.json"


def friendly_model_name(model_id: str | None) -> str:
    """Friendly display name for a router model id. Explicit map first, then a small
    generic transform for unmapped claude-* ids (strip the vendor prefix and a trailing
    -YYYYMMDD snapshot date, turn a trailing "name-N-M" version pair into "Name N.M"),
    otherwise the raw id is returned unchanged -- never guessed."""
    if not model_id:
        return ""
    if model_id in FRIENDLY_MODEL_NAMES:
        return FRIENDLY_MODEL_NAMES[model_id]
    if not model_id.startswith("claude-"):
        return model_id
    name = re.sub(r"-\d{8}$", "", model_id[len("claude-"):])
    m = re.match(r"^([a-zA-Z]+)-(\d+)-(\d+)$", name)
    if m:
        return f"{m.group(1).capitalize()} {m.group(2)}.{m.group(3)}"
    m2 = re.match(r"^([a-zA-Z]+)-(\d+)$", name)
    if m2:
        return f"{m2.group(1).capitalize()} {m2.group(2)}"
    return name.replace("-", " ").title()


def _frontier_nickname_from_claude_pattern(pattern: str) -> str:
    base = pattern
    if base.startswith("claude-"):
        base = base[len("claude-"):]
    base = base.rstrip("*").rstrip("-")
    m = re.match(r"^([a-zA-Z]+)", base)
    return m.group(1).capitalize() if m else base


def _frontier_nickname_from_codex_model(model_id: str) -> str:
    friendly = friendly_model_name(model_id)
    parts = friendly.split()
    return parts[-1] if parts else friendly


def format_week_range(monday: date, sunday: date) -> str:
    if monday.month == sunday.month:
        return f"{monday.strftime('%b')} {monday.day}-{sunday.day}"
    return f"{monday.strftime('%b')} {monday.day}-{sunday.strftime('%b')} {sunday.day}"


def previous_complete_iso_week(today_et: date) -> tuple[int, int]:
    """The most recent complete ISO week (Mon-Sun, ET), strictly before the week
    containing today_et."""
    iso_year, iso_week, iso_weekday = today_et.isocalendar()
    monday_this_week = today_et - timedelta(days=iso_weekday - 1)
    prev_monday = monday_this_week - timedelta(days=7)
    y, w, _ = prev_monday.isocalendar()
    return y, w


def _load_json_object(path: Path):
    try:
        if not path.is_file():
            return None
        return json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return None


def _live_roster_jobs(state_dir: Path) -> dict:
    roster_path = state_dir / "roster.json"
    candidate = _load_json_object(roster_path)
    if isinstance(candidate, dict) and isinstance(candidate.get("jobs"), dict):
        return candidate["jobs"]
    default = _load_json_object(DEFAULT_ROSTER_PATH)
    if isinstance(default, dict) and isinstance(default.get("jobs"), dict):
        return default["jobs"]
    return {}


def compute_pending_roster_proposal(state_dir: Path) -> bool:
    """Mirrors approve-roster.ps1: a proposal file's own `approved` field is
    never mutated by -Approve (only <state>/roster.json is), so pending-ness is decided by
    comparing the proposal's job picks against the live, approved roster -- covering a
    partial -Jobs approval, where only some jobs match."""
    try:
        latest = _load_json_object(state_dir / "roster-proposals" / "latest.json")
        if not isinstance(latest, dict) or not latest.get("proposal"):
            return False
        proposal = _load_json_object(Path(str(latest["proposal"])))
        if not isinstance(proposal, dict):
            return False
        roster_path = state_dir / "roster.json"
        live = _load_json_object(roster_path)
        if not isinstance(live, dict) or live.get("approved") is not True:
            # Never approved (or invalid) live state: any proposal on file is pending.
            return True
        proposal_jobs = proposal.get("jobs") or {}
        live_jobs = live.get("jobs") or {}
        for job in ROUTER_JOBS:
            p = proposal_jobs.get(job) or {}
            entry = live_jobs.get(job) or {}
            if any(p.get(field) != entry.get(field) for field in ("first", "backup", "first_effort", "backup_effort", "first_efforts", "backup_efforts", "category_overrides", "first_vendor_pin", "backup_vendor_pin")):
                return True
        return False
    except Exception:
        return False


def compute_active_drift_marks(state_dir: Path) -> list[dict]:
    """Active drift marks: entries in drift-marks.json not matched by a drift-declines.json
    entry for the same job/model (approve-roster.ps1 -DeclineDrift normally removes the
    mark outright; the decline-list cross-check is a defensive extra)."""
    try:
        marks = _load_json_object(state_dir / "drift-marks.json")
        if not isinstance(marks, list):
            return []
        declines = _load_json_object(state_dir / "drift-declines.json")
        declined_pairs = {
            (d.get("job"), d.get("model")) for d in declines if isinstance(d, dict)
        } if isinstance(declines, list) else set()
        active = []
        for m in marks:
            if not isinstance(m, dict):
                continue
            job = m.get("job")
            model = m.get("model")
            if not job or not model:
                continue
            if (job, model) in declined_pairs:
                continue
            active.append(m)
        return active
    except Exception:
        return []


def ps_quote(value: str) -> str:
    return "'" + value.replace("'", "''") + "'"


def research_episodes(state_dir: Path, repo_root: Path = REPO_ROOT) -> tuple[list[str], list[str]]:
    """Mirror research recovery and cadence stopped-item records, without displaying raw errors."""
    passes = load_jsonl(state_dir / "readings" / "passes.jsonl")
    queue = _load_json_object(state_dir / "research-queue.json")
    queue = queue if isinstance(queue, list) else []
    failures: dict[str, list[tuple[datetime, Path]]] = {}
    for path in (state_dir / "research-failures").glob("*.txt"):
        match = re.match(r"^([^@]+)@(\d{8}T\d{9})(?:-|\.txt$)", path.name)
        if match:
            at = datetime.strptime(match[2], "%Y%m%dT%H%M%S%f").replace(tzinfo=ET_ZONE)
            failures.setdefault(match[1], []).append((at, path))
    lines: list[str] = []
    needs: list[str] = []
    for category, files in sorted(failures.items()):
        reading = _load_json_object(state_dir / "readings" / f"{category}.json") or {}
        recovered = None
        if any(r.get("results") for r in reading.get("readings", [])):
            recovered = parse_ts(reading.get("researched_at"))
            if recovered is None:
                times = [parse_ts(p.get("completed_at")) for p in passes
                         if category in p.get("categories", []) and "failed_categories" in p
                         and category not in p["failed_categories"] and not p.get("interrupted")
                         and not p.get("deferred")]
                recovered = max((t for t in times if t), default=None)
        open_files = sorted((at, path) for at, path in files if recovered is None or at > recovered)
        if not open_files:
            continue
        at, first_path = open_files[0]
        stopped: dict[str, dict] = {}
        for _, path in open_files:
            for text in path.read_text(encoding="utf-8").splitlines():
                if text.startswith("stopped_item: "):
                    try:
                        item = json.loads(text.removeprefix("stopped_item: "))
                    except ValueError:
                        continue
                    stopped[json.dumps(item, sort_keys=True)] = item
        for item in stopped.values():
            script = repo_root / "scripts" / "model-router" / "run-router-cadence.ps1"
            cmd = (f". {ps_quote(str(script))}; Add-RouterResearchQueueItem "
                   f"-Model {ps_quote(item['model'])} -Trigger {ps_quote(item['trigger'])} "
                   f"-Categories @({','.join(ps_quote(c) for c in item['categories'])}) "
                   f"-DueAt (Get-Date) -Reason {ps_quote(item['reason'])}")
            needs.append(f"research for the {category} check stopped unexplained. Re-enqueue: `{cmd}`")
        queued = any(category in item.get("categories", []) for item in queue)
        unexplained = bool(stopped) or (not queued and any(
            p.get("interrupted") and p.get("diagnosis") == "unexplained"
            and category in p.get("categories", [])
            and any(str(p.get("pass_id", "")) in path.name for _, path in open_files)
            for p in passes if p.get("pass_id")))
        if unexplained and not stopped:
            needs.append(f"the {category} research check stopped unexplained. Inspect `{first_path}` before rerunning.")
        line = (f"Research: the {category} check has failed since {at:%a} {at.hour % 12 or 12}:{at:%M %p} ET. "
                f"See `{first_path}`.")
        if unexplained:
            line += " See Needs you to re-enqueue the unexplained stop."
        elif queued:
            line += " It will run again at the next overnight run."
        lines.append(line)
    return lines, needs


def vendor_error_needs(state_dir: Path, repo_root: Path = REPO_ROOT) -> list[str]:
    events = load_jsonl(state_dir / "alert-log.jsonl")
    acknowledged = {e.get("key") for e in events if e.get("event") == "acknowledged"}
    delivered = {e["key"] for e in events if e.get("event") == "delivered"
                 and str(e.get("key", "")).startswith("vendor-error:")}
    script = repo_root / "scripts" / "model-router" / "send-router-alert.ps1"
    return [f"{key.split(':')[1].capitalize()} stopped work after an unexplained error ({key}). "
            f"Acknowledge: `pwsh -NoProfile -File {ps_quote(str(script))} -Acknowledge {ps_quote(key)}`"
            for key in sorted(delivered - acknowledged)]


def compute_needs_you_lines(state_dir: Path, repo_root: Path = REPO_ROOT) -> list[str]:
    lines: list[str] = []
    approve_script = repo_root / "scripts" / "model-router" / "approve-roster.ps1"
    tasks = repo_root / 'scripts/model-router/bench/tasks'
    approval = _load_json_object(state_dir / 'bench/golden-approval.json')
    if tasks.is_dir():
        sys.path.insert(0, str(tasks.parent))
        from review import bank_hash, private_bank_path, private_bank_warning
        warning = private_bank_warning(tasks, private_bank_path(state_dir), approval if isinstance(approval, dict) else {})
        if warning:
            lines.append(warning)
        if not isinstance(approval, dict) or approval.get('task_bank_sha256') != bank_hash(tasks, private_bank_path(state_dir)) or approval.get('approved') is not True:
            lines.append('the bench golden review is waiting for your OK; comparisons remain in shadow mode.')
    jobs = _live_roster_jobs(state_dir)
    digest = bank_hash(tasks, private_bank_path(state_dir)) if tasks.is_dir() else None
    default_config = _load_json_object(repo_root / 'scripts/model-router/bench/bench-config.json') or {}
    config_path = state_dir / 'bench/judge-config.json'
    evidence_config = _load_json_object(config_path) if config_path.exists() else default_config
    rubric_jobs = {metadata['job'] for path in tasks.glob('*/task.json')
                   if isinstance(metadata := _load_json_object(path), dict) and metadata.get('grader') == 'rubric'}

    def evidence_valid(job: str, evidence: object) -> bool:
        if (not isinstance(evidence, dict) or digest is None or evidence.get('task_bank_sha256') != digest
                or not isinstance(approval, dict) or approval.get('approved') is not True
                or approval.get('task_bank_sha256') != digest):
            return False
        if job not in rubric_jobs:
            return True
        if not isinstance(evidence_config, dict):
            return False
        pair = evidence_config.get('judges')
        effort = evidence_config.get('judge_effort', default_config.get('judge_effort'))
        return (isinstance(pair, dict) and set(pair) == {'claude', 'codex'}
                and all(isinstance(model, str) and model for model in pair.values())
                and len(set(pair.values())) == 2 and isinstance(effort, str) and effort in {'low', 'medium', 'high'}
                and evidence.get('judge_pair') == pair and evidence.get('judge_effort') == effort)

    for path in sorted((state_dir / 'effort-proposals').glob('*.json')):
        swap = _load_json_object(path)
        if isinstance(swap, dict) and swap.get('status') == 'pending':
            entry = jobs.get(swap.get('job'), {})
            if entry.get('first') == swap.get('model') and entry.get('first_efforts', {}).get(swap.get('tier', 'standard'), entry.get('first_effort')) == swap.get('current_effort'):
                if not evidence_valid(swap.get('job'), swap.get('bench_evidence')):
                    lines.append(f"the {swap['job']} effort proposal has stale or legacy benchmark evidence; rerun its comparison before approval.")
                    continue
                lines.append(f"an effort swap for {swap['job']} ({swap['current_effort']} to {swap['proposed_effort']}) is waiting for your OK: `pwsh -NoProfile -File \"{approve_script}\" -ApproveEffort -Job {swap['job']} -Difficulty {swap.get('tier', 'standard')}`")
    ties = [tie for path in sorted((state_dir / 'tie-proposals').glob('*.json'))
            if isinstance(tie := _load_json_object(path), dict) and tie.get('status') == 'pending']
    if ties:
        lines.append(f"{len(ties)} tie proposal(s) pending Danny's OK: `pwsh -NoProfile -File \"{approve_script}\" -Show`")
    # An existing malformed config cannot silently fall back to shipped judges.
    config = evidence_config
    disagreements = []
    if isinstance(config, dict):
        pair = config.get('judges')
        judge_effort = config.get('judge_effort', default_config.get('judge_effort'))
        if (isinstance(pair, dict) and set(pair) == {'claude', 'codex'}
                and all(isinstance(model, str) and model for model in pair.values())
                and len(set(pair.values())) == 2
                and isinstance(judge_effort, str) and judge_effort in {'low', 'medium', 'high'}):
            judges = set(pair.values())
            disagreements = [r for r in load_outcomes(state_dir / 'outcomes.jsonl')
                             if r.get('source') == 'bench' and r.get('disagreement')
                             and r.get('task_bank_sha256') == digest and set(r.get('judge_models', [])) == judges
                             and r.get('judge_effort') == judge_effort]
    if disagreements:
        lines.append(f'{len(disagreements)} bench judge disagreements need rubric review.')
    if compute_pending_roster_proposal(state_dir):
        cmd = f'pwsh -NoProfile -File "{approve_script}" -Show'
        latest = _load_json_object(state_dir / 'roster-proposals/latest.json') or {}
        proposal_path = latest.get('proposal')
        proposal = _load_json_object(Path(proposal_path)) if isinstance(proposal_path, str) else {}
        proposal = proposal or {}
        changes = proposal.get('changes', [])
        stale = (isinstance(proposal_path, str) and proposal_path.endswith('-drift.json') and 'changes' not in proposal)
        stale |= any(not evidence_valid(change.get('job'), change.get('bench_evidence'))
                     for change in changes if isinstance(change, dict)
                     and ('bench_evidence' in change or 'pass_id' in proposal or '; Bench ' in str(change.get('evidence', ''))))
        if stale:
            lines.append(f"the model-list proposal includes stale or legacy benchmark evidence; rerun affected comparisons. Review details: `{cmd}`")
        else:
            lines.append(f"a proposed change to the model list is waiting for your OK. Review it: `{cmd}`")
    jobs = _live_roster_jobs(state_dir)
    roster = _load_json_object(state_dir / "roster.json") or {}
    category_jobs = roster.get("category_jobs") or (_load_json_object(DEFAULT_ROSTER_PATH) or {}).get("category_jobs", {})
    for mark in compute_active_drift_marks(state_dir):
        job = mark.get("job")
        first = mark.get("model")
        entry = jobs.get(job) or {}
        overrides = entry.get("category_overrides") or {}
        backups = set()
        for category, category_job in category_jobs.items():
            if category_job != job:
                continue
            picks = overrides.get(category) or {}
            if (picks.get("first") or {}).get("model", entry.get("first")) == first:
                backup = (picks.get("backup") or {}).get("model", entry.get("backup"))
                if backup:
                    backups.add(backup)
        if not backups:
            continue
        backup_names = ", ".join(friendly_model_name(model) for model in sorted(backups))
        cmd = f'pwsh -NoProfile -File "{approve_script}" -DeclineDrift -Job {job}'
        lines.append(
            f"the {job} job is on its backup ({backup_names}) because "
            f"{friendly_model_name(first)} has been underperforming. Decide: `{cmd}`"
        )
    lines.extend(research_episodes(state_dir, repo_root)[1])
    lines.extend(vendor_error_needs(state_dir, repo_root))
    return lines


def render_needs_you(lines: list[str]) -> str:
    if not lines:
        return "Needs you: nothing"
    return "\n".join(["Needs you:"] + [f"- {line}" for line in lines])


def top_models(work_by_model: list[dict], n: int = 3) -> list[dict]:
    priced = [
        m for m in work_by_model
        if m.get("api_equivalent_usd") is not None and m.get("model") not in (None, "unset")
    ]
    return sorted(priced, key=lambda m: -(m.get("share_pct") or 0))[:n]


def render_headline(report: dict) -> str:
    total_api = sum(vw.api_equivalent_usd for vw in report["vendors"].values())
    total_sub = sum(vw.subscription_usd for vw in report["vendors"].values())
    line = f"Your plans covered ${round(total_api):,} of work for ${round(total_sub):,} in subscription cost"
    if total_api < total_sub:
        line += " (API pricing would have been cheaper this week)"
    return line + "."


def render_vendor_lines(vendors: dict) -> list[str]:
    labels = {"claude": "Claude", "codex": "Codex"}
    lines = []
    for host in ("claude", "codex"):
        vw = vendors.get(host)
        if not vw:
            continue
        lines.append(
            f"- {labels[host]}: ${round(vw.api_equivalent_usd):,} of work (at API prices) "
            f"on a ${round(vw.subscription_usd):,}/wk plan"
        )
    return lines


def render_codex_limit_line(vendors: dict) -> str | None:
    vw = vendors.get("codex")
    if not vw:
        return None
    if vw.blocked_minutes is None:
        return "Codex usage limit: no data"
    if vw.blocked_minutes <= 0:
        return "Codex usage limit: never hit"
    minutes = int(round(vw.blocked_minutes))
    hours, mins = divmod(minutes, 60)
    if hours > 0:
        duration = f"{hours}h {mins}m" if mins else f"{hours}h"
    else:
        duration = f"{mins}m"
    return f"Codex usage limit: maxed out for about {duration}"


def render_frontier_line(report: dict, frontier_models: dict) -> str:
    nicknames: list[str] = []
    for pattern in frontier_models.get("claude_patterns", []):
        nick = _frontier_nickname_from_claude_pattern(pattern)
        if nick and nick not in nicknames:
            nicknames.append(nick)
    for model in frontier_models.get("codex_models", []):
        nick = _frontier_nickname_from_codex_model(model)
        if nick and nick not in nicknames:
            nicknames.append(nick)
    label = f"Frontier models ({'/'.join(nicknames)})" if nicknames else "Frontier models"
    frontier = report["frontier"]
    if frontier["model_ids"]:
        names = ", ".join(friendly_model_name(m) for m in frontier["model_ids"])
        return f"{label}: used - {names}, ${round(frontier['api_equivalent_usd']):,} of work at API prices"
    return f"{label}: not used"


def render_discord_summary(reports: list[dict], today_et: date, state_dir: Path,
                            repo_root: Path = REPO_ROOT,
                            frontier_path: Path = FRONTIER_MODELS_PATH) -> tuple[str, str]:
    """Build the weekly plain-language Discord DM for the last complete ET week.
    Returns (week_label, message). Never touches state files that must not exist yet;
    read-only against roster/proposal/drift state, all of which may be missing or corrupt."""
    iso_year, iso_week = previous_complete_iso_week(today_et)
    label = week_label(iso_year, iso_week)
    monday, sunday = week_bounds_et(iso_year, iso_week)
    header = f"**Model router - week of {format_week_range(monday, sunday)}**"
    research_lines, research_needs = research_episodes(state_dir, repo_root)
    required_needs = research_needs + vendor_error_needs(state_dir, repo_root)
    base_needs = [line for line in compute_needs_you_lines(state_dir, repo_root) if line not in required_needs]
    needs_you_text = render_needs_you(base_needs) if not required_needs else "\n".join(base_needs)
    required = research_lines + ([render_needs_you(required_needs)] if required_needs else [])

    report = next(
        (r for r in reports if (r["iso_year"], r["iso_week"]) == (iso_year, iso_week)), None
    )
    if report is None:
        message = "\n".join([header, "No model usage was recorded last week.",
                             load_quota_reset_context(state_dir), needs_you_text])
        return label, "\n".join([message, *required])

    frontier_models = json.loads(frontier_path.read_text(encoding="utf-8"))
    lines = [header]
    lines.append(load_quota_reset_context(state_dir))
    if report.get("routing_by_task"):
        lines.extend(routing_headline_lines(report)[:2])
    lines.append(render_headline(report))
    lines.extend(render_vendor_lines(report["vendors"]))
    top = top_models(report["work_by_model"])
    if top:
        most_used = " - ".join(
            f"{friendly_model_name(m['model'])} "
            + (f"{round(m['share_pct'])}%" if m['share_pct'] is not None else "n/a")
            for m in top
        )
        lines.append(f"Most used: {most_used}")
    lines.append(render_frontier_line(report, frontier_models))
    codex_line = render_codex_limit_line(report["vendors"])
    if codex_line:
        lines.append(codex_line)
    if "codex" in report["vendors"]:
        lines.append(current_reading_text(report, render_codex_usage(report.get("codex_usage"))))
    if "claude" in report["vendors"]:
        lines.append(current_reading_text(report, render_claude_usage(report.get("claude_usage"))))
        lines.append(CLAUDE_BLOCKED_NOTE)
    if "claude" in report["vendors"] or report.get("routing", {}).get("workstations"):
        lines.append(render_routing_line(report))
    for item in report.get('difficulty_dispatches', []):
        lines.append(f"Difficulty - {item['workstation']}: {item['standard']} standard, {item['hard']} hard dispatches")
    lines.append(needs_you_text)
    html_path = state_dir / "cost-reports" / f"weekly-{label}.html"
    lines.append(f"Full report: `{html_path}`")
    # The alert transport paginates the complete report, including action commands.
    return label, "\n".join([*lines, *required])


def main() -> None:
    if sys.platform != "linux":
        raise SystemExit("ROUTER_OWNER: Weekly cost reporting is owned by the Linux session host (CT202).")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--state-dir", type=Path, default=None)
    parser.add_argument("--prices", type=Path, default=DEFAULT_PRICES_PATH)
    parser.add_argument("--refresh-failed", action="append", choices=("codex", "claude"), default=[],
                        help="vendor whose quota refresh just failed; its older reading is labeled stale")
    args = parser.parse_args()

    state_dir = ensure_state_gitignore(Path(args.state_dir) if args.state_dir else get_router_state_dir())
    usage_path = state_dir / "usage-all-sessions.jsonl"
    out_dir = state_dir / "cost-reports"
    out_dir.mkdir(parents=True, exist_ok=True)

    prices = load_prices(args.prices)
    usage_rows, rate_rows = load_usage_all_sessions(usage_path)
    routing_rows = [row for row in load_jsonl(usage_path) if row.get("kind") == "routing"]
    dispatches = difficulty_dispatches(state_dir)
    reports = build_weekly_reports(usage_rows, rate_rows, prices, routing_rows=routing_rows, dispatch_rows=dispatches,
                                   outcome_rows=load_outcomes(state_dir / "outcomes.jsonl"))
    claude_usage = load_claude_usage(state_dir, refresh_failed="claude" in args.refresh_failed)
    codex_usage = load_codex_usage(state_dir, refresh_failed="codex" in args.refresh_failed)
    quota_reset_context = load_quota_reset_context(state_dir)
    for report in reports:
        report["quota_reset_context"] = quota_reset_context
        report["claude_usage"] = claude_usage
        report["codex_usage"] = codex_usage
        report['difficulty_dispatches'] = difficulty_split(dispatches, report['iso_year'], report['iso_week'])

    if not reports:
        print("DT_MODEL_ROUTER_COST_REPORT: no usage data found; nothing written.")
    else:
        latest_md = None
        for report in sorted(reports, key=lambda r: (r["iso_year"], r["iso_week"])):
            md = render_markdown(report)
            out_html = render_html(report)
            (out_dir / f"weekly-{report['label']}.md").write_text(md, encoding="utf-8")
            (out_dir / f"weekly-{report['label']}.html").write_text(out_html, encoding="utf-8")
            latest_md = md
        if latest_md is not None:
            (out_dir / "latest.md").write_text(latest_md, encoding="utf-8")

        last = reports[-1]
        lines = [f"DT_MODEL_ROUTER_COST_REPORT: {len(reports)} week(s) written; latest {last['label']}:"]
        for host in ("claude", "codex"):
            vw = last["vendors"].get(host)
            if vw:
                lines.append(f"  {vw.label}: subscription {fmt_usd(vw.subscription_usd)} vs "
                             f"API-equivalent {fmt_usd(vw.api_equivalent_usd)} "
                             f"({len(vw.dates_seen)} of {len(vw.dates_seen) + len(vw.gap_dates)} ET days covered)")
        print("\n".join(lines))

    label, message = render_discord_summary(reports, datetime.now(tz=ET_ZONE).date(), state_dir)
    discord_path = out_dir / "discord-summary.json"
    discord_path.write_text(
        json.dumps({"key": f"weekly-report:{label}", "message": message}, ensure_ascii=False),
        encoding="utf-8",
    )


if __name__ == "__main__":
    main()
