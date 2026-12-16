"""Loopback golden review. Callers supply isolated or live state explicitly.

No alerts, browser launches, or implicit approvals. A bank edit resets every choice.
"""
from __future__ import annotations

import argparse
from datetime import date, datetime, timezone
import hashlib
import importlib.util
from html import escape
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
from pathlib import Path
import secrets
import re
import time
from typing import Any
from urllib.parse import parse_qs


TASKS = Path(__file__).resolve().parent / "tasks"
# Load the sibling also when this module is loaded by file path (review tests).
_versions_spec = importlib.util.spec_from_file_location("bench_task_versions", TASKS.parent / "task_versions.py")
assert _versions_spec and _versions_spec.loader
_versions = importlib.util.module_from_spec(_versions_spec)
_versions_spec.loader.exec_module(_versions)
IGNORED = {"node_modules", "__pycache__", ".pytest_cache"}


def private_bank_path(state: Path) -> Path:
    """Private tasks live beside the router state directory, outside its ignores."""
    return state.resolve().parent / "bench-private-bank"


def reject_reserved_folder(tasks: Path) -> None:
    if any(p.is_dir() and p.name.casefold() == "private" for p in tasks.glob("*")):
        raise ValueError(f"In-repo task folder 'private' is reserved: {tasks / 'private'}")


def bank_files(tasks: Path) -> list[Path]:
    """Versioned bank bytes, excluding generated dependency/cache directories."""
    # Prune ignored folders during the walk: a provisioned harness node_modules holds
    # thousands of files, and walking then filtering them made every hash ~10x slower.
    files = []
    for directory, folders, names in os.walk(tasks):
        folders[:] = [name for name in folders if name not in IGNORED]
        files.extend(Path(directory) / name for name in names
                     if name not in IGNORED and (Path(directory) / name).is_file())
    return sorted(files, key=lambda p: p.relative_to(tasks).as_posix())


def private_files(private: Path) -> list[Path]:
    """Enumerate private bytes without silently swallowing permission errors."""
    def fail(error: OSError) -> None:
        raise error
    if not private.exists():
        return []
    if not private.is_dir():
        raise OSError(f"Private bank is not a folder: {private}")
    files = []
    for directory, folders, names in os.walk(private, onerror=fail):
        folders[:] = [name for name in folders if name not in IGNORED]
        files.extend(Path(directory) / name for name in names
                     if name not in IGNORED and (Path(directory) / name).is_file())
    return sorted(files, key=lambda p: p.relative_to(private).as_posix())


def bank_hash(tasks: Path, private: Path | None = None) -> str:
    reject_reserved_folder(tasks)
    digest = hashlib.sha256()
    entries = [(p.relative_to(tasks).as_posix(), p.read_bytes()) for p in bank_files(tasks)]
    if private is not None:
        try:
            entries += [("private/" + p.relative_to(private).as_posix(), p.read_bytes())
                        for p in private_files(private)]
        except OSError:
            # An unavailable bank cannot retain its approved identity. Review and
            # reports explain the loss using the approval's private task ids.
            pass
    for relative, data in entries:
        name = relative.encode()
        digest.update(len(name).to_bytes(8, "big") + name)
        digest.update(len(data).to_bytes(8, "big") + data)
    return digest.hexdigest()


class FreezeRefusal(ValueError):
    """A frozen bank must be restored or deliberately unfrozen before writing."""


def bank_fingerprints(tasks: Path, private: Path) -> dict[str, str]:
    """Strict enumeration of the raw hash inputs, including unreadable paths."""
    try:
        reject_reserved_folder(tasks)
    except ValueError as error:
        raise FreezeRefusal(f"Bank freeze: {error}") from error
    result = {}
    for root, prefix in ((tasks, ""), (private, "private/")):
        def fail(error: OSError) -> None:
            raise FreezeRefusal(f"Bank freeze: unreadable {prefix}{Path(error.filename).relative_to(root).as_posix()}") from error
        if not root.exists():
            continue
        if not root.is_dir():
            raise FreezeRefusal(f"Bank freeze: unreadable {prefix or root}")
        for directory, folders, names in os.walk(root, onerror=fail):
            folders[:] = [name for name in folders if name not in IGNORED]
            for name in names:
                if name in IGNORED:
                    continue
                path = Path(directory) / name
                relative = prefix + path.relative_to(root).as_posix()
                try:
                    if not path.is_file():
                        raise OSError("input is not a readable regular file")
                    result[relative] = hashlib.sha256(path.read_bytes()).hexdigest()
                except OSError as error:
                    raise FreezeRefusal(f"Bank freeze: unreadable {relative}") from error
    return dict(sorted(result.items()))


def read_freeze(state: Path) -> dict[str, Any] | None:
    path = state / "bank-freeze.json"
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
        valid_hash = lambda v: isinstance(v, str) and re.fullmatch(r"[0-9a-f]{64}", v) is not None
        if (not isinstance(value, dict) or type(value.get("schema_version")) is not int
                or value["schema_version"] != 1 or not valid_hash(value.get("task_bank_sha256"))
                or not isinstance(value.get("files"), dict) or not value["files"]
                or not all(isinstance(k, str) and k and not k.startswith("/")
                           and "\\" not in k and all(p not in ("", ".", "..") for p in k.split("/"))
                           and valid_hash(v) for k, v in value["files"].items())
                or not isinstance(value.get("reason"), str) or not value["reason"].strip()
                or not isinstance(value.get("date"), str)):
            raise ValueError("invalid marker fields")
        datetime.fromisoformat(value["date"])
        return value
    except FileNotFoundError:
        if not path.is_symlink():
            return None
        raise FreezeRefusal(f"Bank freeze: corrupt marker {path}")
    except (OSError, ValueError, UnicodeError) as error:
        raise FreezeRefusal(f"Bank freeze: corrupt marker {path}: {error}") from error


def check_freeze(tasks: Path, state: Path) -> None:
    marker = read_freeze(state)
    if marker is None:
        return
    # Validate every pinned task's choice. A stale aggregate approved flag cannot
    # release the freeze, nor can an incomplete/empty choices object.
    ids = {Path(name).parent.name for name in marker["files"]
           if name.endswith("/task.json") and len(name.split("/")) == (3 if name.startswith("private/") else 2)}
    try:
        approval = json.loads((state / "golden-approval.json").read_text(encoding="utf-8"))
        if (isinstance(approval, dict) and approval.get("approved") is True
                and approval.get("task_bank_sha256") == marker["task_bank_sha256"]
                and ids and isinstance(approval.get("tasks"), dict)
                and set(approval["tasks"]) == ids
                and all(choice == "approved" for choice in approval["tasks"].values())):
            return
    except (OSError, ValueError, UnicodeError):
        pass
    files = bank_fingerprints(tasks, private_bank_path(state.parent))
    changed = sorted(name for name in marker["files"].keys() | files.keys()
                     if marker["files"].get(name) != files.get(name))
    if changed:
        raise FreezeRefusal("Bank freeze: changed inputs: " + ", ".join(changed))
    if bank_hash(tasks, private_bank_path(state.parent)) != marker["task_bank_sha256"]:
        raise FreezeRefusal("Bank freeze: marker hash does not match pinned inputs")


def freeze_bank(tasks: Path, state: Path, expected_hash: str, reason: str) -> None:
    if read_freeze(state) is not None:
        raise FreezeRefusal("Bank freeze: marker already exists; explicitly unfreeze first")
    if not reason.strip():
        raise FreezeRefusal("Bank freeze: reason is required")
    files = bank_fingerprints(tasks, private_bank_path(state.parent))
    digest = bank_hash(tasks, private_bank_path(state.parent))
    if not files or digest != expected_hash:
        raise FreezeRefusal(f"Bank freeze: expected full hash mismatch (current {digest})")
    state.mkdir(parents=True, exist_ok=True)
    with (state / "bank-freeze.json").open("x", encoding="utf-8") as stream:
        json.dump(dict(schema_version=1, task_bank_sha256=digest, files=files,
                       reason=reason, date=datetime.now(timezone.utc).isoformat()), stream, indent=2)
        stream.write("\n")


def task_folders(tasks: Path, private: Path | None = None) -> dict[str, tuple[Path, bool]]:
    reject_reserved_folder(tasks)
    loaded = {p.parent.name: (p.parent, False) for p in sorted(tasks.glob("*/task.json"))}
    seen: set[str] = set()
    for task_id in loaded:
        if task_id.casefold() in seen:
            raise ValueError(f"Duplicate task id: {task_id}")
        seen.add(task_id.casefold())
    if private is not None:
        try:
            files = private_files(private)
            # Check readability before exposing a partially available bank.
            for path in files:
                path.read_bytes()
            folders = [p for p in private.iterdir() if p.is_dir() and p.name not in IGNORED] if private.exists() else []
        except OSError:
            files, folders = [], []
        for path in files:
            if path.name == "task.json" and len(path.relative_to(private).parts) != 2:
                raise ValueError(f"Private task.json is at an invalid depth in folder: {path.parent}")
        for folder in sorted(folders):
            path = folder / "task.json"
            if path not in files:
                raise ValueError(f"Private task folder has no parseable task.json: {folder}")
            try:
                task = json.loads(path.read_text(encoding="utf-8"))
            except (ValueError, UnicodeError) as error:
                raise ValueError(f"Invalid JSON in private task file: {path}") from error
            if not isinstance(task, dict) or any(key not in task for key in ("job", "grader", "category")):
                raise ValueError(f"Private task file must be an object with job, grader and category: {path}")
        for path in files:
            if path.name != "task.json" or len(path.relative_to(private).parts) != 2:
                continue
            task_id = path.parent.name
            if task_id.casefold() in seen:
                raise ValueError(f"Duplicate task id in in-repo and private banks: {task_id}")
            seen.add(task_id.casefold())
            loaded[task_id] = (path.parent, True)
    for task_id, (folder, _) in loaded.items():
        metadata = json.loads((folder / "task.json").read_text(encoding="utf-8"))
        if metadata.get("grader") == "ranked":
            tiers = metadata.get("tiers")
            if (not isinstance(tiers, list) or not tiers
                    or any(tier not in ("standard", "hard") for tier in tiers)):
                raise ValueError(f"Ranked task {task_id} must have a non-empty tiers list containing only standard or hard.")
    return dict(sorted(loaded.items()))


def private_bank_warning(tasks: Path, private: Path, approval: dict[str, Any]) -> str | None:
    if not approval.get("private_task_ids") or (not approval.get("private_bank_warning")
            and approval.get("task_bank_sha256") == bank_hash(tasks, private)):
        return None
    try:
        if not private.exists():
            raise FileNotFoundError(private)
        for path in private_files(private):
            path.read_bytes()
    except OSError:
        return f"The private bank folder {private.resolve()} is missing or unreadable; approval is reset."
    return None


def replace_with_retry(source: Path, target: Path) -> None:
    for attempt in range(5):
        try:
            source.replace(target)
            return
        except PermissionError:
            # Windows briefly denies the rename while a scanner holds the file.
            if attempt == 4:
                raise
            time.sleep(0.1 * (attempt + 1))


class Review:
    def __init__(self, tasks: Path, state: Path) -> None:
        self.tasks = tasks.resolve()
        self.state = state.resolve()
        self.private = private_bank_path(self.state.parent)
        self.approval_path = self.state / "golden-approval.json"
        self.artifact_path = self.state / "review" / f"{date.today().isoformat()}-golden-review.html"
        self.token = secrets.token_urlsafe(32)
        check_freeze(self.tasks, self.state)
        self.loaded = task_folders(self.tasks, self.private)
        self.ids = list(self.loaded)
        if not self.ids:
            raise ValueError("Task bank is empty")
        self.refresh()

    def save(self, value: dict[str, Any]) -> None:
        check_freeze(self.tasks, self.state)
        self.state.mkdir(parents=True, exist_ok=True)
        temporary = self.approval_path.with_suffix(".tmp")
        temporary.write_text(json.dumps(value, indent=2) + "\n", encoding="utf-8")
        replace_with_retry(temporary, self.approval_path)
        digest = bank_hash(self.tasks, self.private)
        hash_path = self.state / "bank-hash.json"
        temporary_hash = hash_path.with_suffix(".tmp")
        temporary_hash.write_text(json.dumps({"task_bank_sha256": digest,
                                             "written_at": datetime.now(timezone.utc).isoformat()}) + "\n", encoding="utf-8")
        replace_with_retry(temporary_hash, hash_path)

    def refresh(self) -> dict[str, Any]:
        check_freeze(self.tasks, self.state)
        self.loaded = task_folders(self.tasks, self.private)
        self.ids = list(self.loaded)
        if not self.ids:
            raise ValueError("Task bank is empty")
        current = bank_hash(self.tasks, self.private)
        try:
            value = json.loads(self.approval_path.read_text(encoding="utf-8"))
        except (FileNotFoundError, json.JSONDecodeError):
            value = {}
        if not isinstance(value, dict):
            value = {}
        warning = private_bank_warning(self.tasks, self.private, value)
        private_ids = [task_id for task_id, (_, is_private) in self.loaded.items() if is_private]
        covered_ids = value.get("private_task_ids", []) if warning else private_ids
        if value.get("task_bank_sha256") != current:
            value = {"schema_version": 1, "task_bank_sha256": current,
                     "dimension_framework": "provisional", "approved": False,
                     "tasks": {task_id: "pending" for task_id in self.ids}}
        versions = {name: _versions.task_version(folder, bank_files(folder))
                    for name, (folder, _) in self.loaded.items()}
        previous_versions = value.get("task_versions", {})
        if not isinstance(previous_versions, dict):
            previous_versions = {}
        value["private_task_ids"] = covered_ids
        value["private_bank_warning"] = warning
        choices = value.get("tasks", {})
        if not isinstance(choices, dict):
            choices = {}
        value["tasks"] = {task_id: choices.get(task_id, "pending")
                          if previous_versions.get(task_id) == versions[task_id] else "pending"
                          for task_id in self.ids}
        value["task_versions"] = versions
        value["index_version"] = current
        value["approved"] = all(choice == "approved" for choice in value["tasks"].values())
        if value["approved"]:
            value["private_task_ids"] = private_ids
            value["private_bank_warning"] = None
        self.save(value)
        self.artifact_path.parent.mkdir(parents=True, exist_ok=True)
        self.artifact_path.write_text(self.render(value), encoding="utf-8")
        return value

    def choose(self, task_id: str, choice: str, expected_hash: str) -> bool:
        value = self.refresh()
        if value["task_bank_sha256"] != expected_hash:
            return False
        if task_id not in self.ids or choice not in {"approved", "needs-change"}:
            raise ValueError("Invalid task or choice")
        metadata = json.loads((self.loaded[task_id][0] / "task.json").read_text(encoding="utf-8"))
        if choice == "approved" and _versions.is_draft(metadata):
            raise ValueError("DRAFT tasks require promotion and golden answers before approval")
        if (choice == "approved" and metadata.get("source") == "session-log"
                and not any((self.loaded[task_id][0] / "golden").glob("*"))):
            raise ValueError("Mined tasks require golden answers or rubrics before approval")
        value["tasks"][task_id] = choice
        value["approved"] = all(v == "approved" for v in value["tasks"].values())
        if value["approved"]:
            value["private_task_ids"] = [task_id for task_id, (_, is_private) in self.loaded.items() if is_private]
            value["private_bank_warning"] = None
        self.save(value)
        self.artifact_path.write_text(self.render(value), encoding="utf-8")
        return True

    def render(self, value: dict[str, Any], url: str | None = None) -> str:
        sections = []
        for task_id in self.ids:
            task, is_private = self.loaded[task_id]
            metadata = json.loads((task / "task.json").read_text(encoding="utf-8"))
            parts = [f'<section id="{escape(task_id, quote=True)}"><h2>{escape(task_id)}{" (private)" if is_private else ""}</h2>',
                     '<p>Approval authorizes sending these sanitized fixtures to every participating answer and judging vendor.</p>',
                     f'<p>Task version: <code>{value["task_versions"][task_id]}</code></p>',
                     f'<p>Category: {escape(str(metadata["category"]))} · Choice: '
                     f'<strong>{escape(value["tasks"][task_id])}</strong></p>']
            paths = [task / "prompt.md"]
            if metadata['grader'] == 'ranked':
                paths.append(task / 'criteria.md')
            paths += sorted(p for p in bank_files(task) if p.relative_to(task).parts[0] in {"fixtures", "golden"})
            for path in paths:
                parts.append(f'<details open><summary>{escape(path.relative_to(task).as_posix())}</summary>'
                             f'<pre>{escape(path.read_text(encoding="utf-8", errors="replace"))}</pre></details>')
            parts.append('<form method="post" action="/choice"><fieldset' + ('>' if url else ' disabled>'))
            for name, content in {"csrf": self.token, "bank_hash": value["task_bank_sha256"], "task_id": task_id}.items():
                parts.append(f'<input type="hidden" name="{name}" value="{escape(content, quote=True)}">')
            parts.append('<button name="choice" value="approved">Approve</button> '
                         '<button name="choice" value="needs-change">Needs change</button></fieldset></form></section>')
            sheet_parts = [part for part in parts if not part.startswith('<input type="hidden"')]
            sheet = ('<!doctype html><html lang="en"><meta charset="utf-8"><title>Task version review</title>'
                     + "".join(sheet_parts).replace('<fieldset>', '<fieldset disabled>') + "</html>")
            sheet_path = self.artifact_path.parent / "tasks" / task_id / f'{value["task_versions"][task_id]}.html'
            sheet_path.parent.mkdir(parents=True, exist_ok=True)
            sheet_path.write_text(sheet, encoding="utf-8")
            sections.append("".join(parts))
        status = "Approved" if value["approved"] else "Pending golden review — shadow mode"
        return ('<!doctype html><html lang="en"><meta charset="utf-8">'
                '<meta name="viewport" content="width=device-width, initial-scale=1">'
                '<title>Internal bench golden review</title><style>'
                'body{font:16px system-ui;max-width:1100px;margin:2rem auto;padding:0 1rem;background:#fafafa;color:#222}'
                'section{border:1px solid #ccc;padding:1rem;margin:1rem 0;background:white}'
                'pre{white-space:pre-wrap;overflow-wrap:anywhere}button{padding:.6rem 1rem;margin:.5rem 0}'
                '.flow{display:block;width:100%;height:auto;margin:1rem 0;background:white;border:1px solid #ccc}'
                '.flow text{font:16px system-ui;fill:#222}.flow .node{fill:#f4f7fb;stroke:#334155;stroke-width:2}'
                '.flow .approved{fill:#e8f5e9;stroke:#216e39}.flow .changed{fill:#fff3e0;stroke:#8a4b08}'
                '.flow .edge{fill:none;stroke:#334155;stroke-width:2;marker-end:url(#arrow)}'
                '@media(max-width:600px){.flow{font-size:14px}.flow text{font-size:14px}}'
                '</style>'
                + (f'<p>Open through the running loopback URL <a href="{escape(url)}">{escape(url)}</a>, '
                   f'inspect all {len(self.ids)} tasks, and select Approve or Needs change; choices save automatically. '
                   'All tasks approved permits non-shadow benchmarking.</p>' if url else
                   f'<p>Static preview: this file cannot save choices. Open through the running loopback review server, '
                   f'inspect all {len(self.ids)} tasks, and select Approve or Needs change; choices save automatically there. '
                   'All tasks approved permits non-shadow benchmarking.</p>') +
                '<h1>Internal bench golden review</h1>'
                f'<p id="status">{status}</p><p>Dimension framework: provisional</p>'
                + (f'<p>{escape(value["private_bank_warning"])}</p>' if value.get("private_bank_warning") else '') +
                f'<p>Bank SHA256: <code>{value["task_bank_sha256"]}</code></p>'
                '<p>Use the loopback review server to save choices. Each task requires your approval.</p>'
                '<svg class="flow" viewBox="0 0 960 300" role="img" aria-labelledby="flow-title flow-desc" '
                'xmlns="http://www.w3.org/2000/svg"><title id="flow-title">Golden review flow</title>'
                '<desc id="flow-desc">Each task starts pending and can be approved or marked needs change. '
                f'All {len(self.ids)} tasks approved makes the bank approved. Any bank byte or path edit resets every task to pending and returns the bank to shadow mode.</desc>'
                '<defs><marker id="arrow" markerWidth="10" markerHeight="10" refX="8" refY="3" orient="auto">'
                '<path d="M0,0 L0,6 L9,3 z" fill="#334155"/></marker></defs>'
                '<rect class="node" x="24" y="38" width="200" height="68" rx="10"/>'
                '<text x="124" y="79" text-anchor="middle">Per-task: pending</text>'
                '<path class="edge" d="M224 62 H304"/><path class="edge" d="M224 82 H264 V126 H304"/>'
                '<rect class="node approved" x="304" y="24" width="210" height="60" rx="10"/>'
                '<text x="409" y="61" text-anchor="middle">approved</text>'
                '<rect class="node changed" x="304" y="96" width="210" height="60" rx="10"/>'
                '<text x="409" y="133" text-anchor="middle">needs-change</text>'
                '<path class="edge" d="M514 54 H594"/>'
                '<rect class="node approved" x="594" y="24" width="340" height="60" rx="10"/>'
                f'<text x="764" y="61" text-anchor="middle">All {len(self.ids)} approved → bank approved</text>'
                '<path class="edge" d="M764 84 V190"/>'
                '<rect class="node changed" x="304" y="190" width="630" height="76" rx="10"/>'
                '<text x="619" y="222" text-anchor="middle">Any bank byte or path edit</text>'
                '<text x="619" y="246" text-anchor="middle">→ all tasks pending; bank returns to shadow mode</text>'
                '<path class="edge" d="M304 228 H124 V106"/></svg>'
                + "".join(sections) + '</html>')


def create_server(tasks: Path, state: Path, port: int = 0) -> HTTPServer:
    if port in {8792, 8802, 9222}:
        raise ValueError("Port reserved by another application")
    review = Review(tasks, state)

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, format: str, *args: object) -> None:
            pass

        def respond(self, status: int, body: str) -> None:
            self.send_response(status)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'")
            self.end_headers()
            self.wfile.write(body.encode())

        def trusted_host(self) -> bool:
            return self.headers.get("Host") == f"127.0.0.1:{self.server.server_port}"

        def do_GET(self) -> None:
            if not self.trusted_host():
                self.respond(403, "Invalid host")
            elif self.path != "/":
                self.respond(404, "Not found")
            else:
                try:
                    self.respond(200, review.render(review.refresh(), f"http://127.0.0.1:{self.server.server_port}/"))
                except FreezeRefusal as error:
                    self.respond(409, escape(str(error)))

        def do_POST(self) -> None:
            origin = f"http://127.0.0.1:{self.server.server_port}"
            if (not self.trusted_host() or self.headers.get("Origin") not in (None, origin)
                    or self.headers.get("Sec-Fetch-Site") == "cross-site"):
                self.respond(403, "Cross-origin write rejected")
                return
            if self.path != "/choice":
                self.respond(404, "Not found")
                return
            try:
                length = int(self.headers.get("Content-Length", "0"))
                if not 0 < length <= 8192 or self.headers.get("Content-Type", "").split(";")[0] != "application/x-www-form-urlencoded":
                    raise ValueError("Invalid request body")
                fields = parse_qs(self.rfile.read(length).decode("utf-8"), strict_parsing=True)
                if set(fields) != {"csrf", "bank_hash", "task_id", "choice"} or any(len(v) != 1 for v in fields.values()):
                    raise ValueError("Invalid fields")
                if not secrets.compare_digest(fields["csrf"][0], review.token):
                    self.respond(403, "Invalid CSRF token")
                    return
                if not review.choose(fields["task_id"][0], fields["choice"][0], fields["bank_hash"][0]):
                    self.respond(409, "Bank changed; reload the review before choosing")
                    return
            except FreezeRefusal as error:
                self.respond(409, escape(str(error)))
                return
            except (ValueError, UnicodeError):
                self.respond(400, "Invalid choice request")
                return
            self.send_response(303)
            self.send_header("Location", "/")
            self.end_headers()

    return HTTPServer(("127.0.0.1", port), Handler)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tasks", type=Path, default=TASKS)
    parser.add_argument("--state", type=Path, required=True, help="bench state folder (explicit; no live default)")
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--generate-only", action="store_true")
    parser.add_argument("--bank-freeze", choices=("freeze", "check", "unfreeze"))
    parser.add_argument("--expected-hash")
    parser.add_argument("--reason")
    parser.add_argument("--confirm-unfreeze", action="store_true")
    args = parser.parse_args()
    if args.bank_freeze:
        try:
            if args.bank_freeze == "freeze":
                if not args.expected_hash or not args.reason:
                    parser.error("freeze requires --expected-hash and --reason")
                freeze_bank(args.tasks, args.state, args.expected_hash, args.reason)
            elif args.bank_freeze == "check":
                check_freeze(args.tasks, args.state)
            else:
                if not args.confirm_unfreeze or not args.reason or not args.reason.strip():
                    parser.error("unfreeze requires --confirm-unfreeze and --reason")
                # Deliberate recovery also works for a corrupt marker.
                (args.state / "bank-freeze.json").unlink()
                print(f"Bank explicitly unfrozen: {args.reason}")
        except (FreezeRefusal, OSError) as error:
            parser.exit(1, f"{error}\n")
        return 0
    if args.generate_only:
        print(Review(args.tasks, args.state).artifact_path)
        return 0
    server = create_server(args.tasks, args.state, args.port)
    print(f"Golden review: http://127.0.0.1:{server.server_port}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
