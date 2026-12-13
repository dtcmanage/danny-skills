"""Disposable Git histories for committed gate reuse (no production services)."""
from __future__ import annotations

import importlib.util
import json
import os
import shutil
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "resolve-gate-scope.py"
PRODUCER = SCRIPT.with_name("record-gate.py")
SPEC = importlib.util.spec_from_file_location("gate_scope", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)
PYTHON = str(Path(sys.executable).resolve())


def pinned_executable(name: str) -> Path:
    found = shutil.which(name)
    if found is None:
        raise ValueError(f"Required maintained executable unavailable: {name}")
    executable = Path(found).resolve(strict=True)
    if not executable.is_file() or not os.access(executable, os.X_OK):
        raise ValueError(f"Required pinned executable not executable: {executable}")
    return executable


# Resolve once, before setUp replaces PATH; never search the inherited PATH again.
GIT = pinned_executable("git")
PWSH = pinned_executable("pwsh")
COMMAND = "& '" + PYTHON.replace("'", "''") + "' gate.py; exit $LASTEXITCODE"
CONTRACTS = ["gate.py", "suites.json"]


def fixture_root() -> Path:
    home = Path.home().absolute()
    cache = home / ".cache"
    root = Path(os.environ.get("DT_GATE_TEST_SCRATCH") or
                cache / "danny-skills-tests" / "gate-scope").absolute()
    parts = [root, *root.parents]
    if (".." in root.parts or not root.is_relative_to(cache) or
            any(part.is_symlink() for part in parts)):
        raise ValueError("Gate test scratch must be a contained non-symlink cache root")
    # Check all existing home/cache components before mkdir or test mutations.
    for part in parts:
        if part.is_relative_to(home) and part.exists():
            if not part.is_dir() or (hasattr(os, "getuid") and part.stat().st_uid != os.getuid()):
                raise ValueError(f"Gate test scratch must be an owned directory: {part}")
    root.mkdir(parents=True, exist_ok=True)
    return root


class GateScopeTests(unittest.TestCase):
    def setUp(self) -> None:
        # The stock gate needs no override; explicit parent roots stay supported.
        # Neither path falls back to OS-temp, user configuration or services.
        root = fixture_root()
        for executable in (Path(PYTHON), GIT, PWSH):
            if not executable.is_file() or not os.access(executable, os.X_OK):
                raise ValueError(f"Required pinned executable missing: {executable}")
        self.temp = tempfile.TemporaryDirectory(prefix="gate scope ", dir=root)
        self.addCleanup(self.temp.cleanup)
        base = Path(self.temp.name)
        for name in ("repo", "bin", "home", "tmp", "templates"):
            (base / name).mkdir()
        for name, executable in (("git", GIT), ("pwsh", PWSH), ("python3", Path(PYTHON))):
            link = base / "bin" / (name + (".exe" if os.name == "nt" else ""))
            try:
                link.symlink_to(executable)
            except OSError as error:
                raise RuntimeError("Gate scope fixtures require host permission to create executable "
                                   "symlinks; no inherited PATH fallback is supported") from error
        env = {"PATH": str(base / "bin"), "HOME": str(base / "home"),
               "USERPROFILE": str(base / "home"),
               "TMPDIR": str(base / "tmp"), "TMP": str(base / "tmp"), "TEMP": str(base / "tmp"),
               "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull,
               "GIT_TEMPLATE_DIR": str(base / "templates"), "GIT_TERMINAL_PROMPT": "0",
               "PYTHONDONTWRITEBYTECODE": "1", "PYTHONNOUSERSITE": "1",
               "DOTNET_EnableDiagnostics": "0", "POWERSHELL_TELEMETRY_OPTOUT": "1",
               "POWERSHELL_UPDATECHECK": "Off", "XDG_CACHE_HOME": str(base / "home/.cache"),
               "XDG_CONFIG_HOME": str(base / "home/.config"),
               "XDG_DATA_HOME": str(base / "home/.local/share"),
               "DT_GATE_TEST_SCRATCH": str(root)}
        # Preserve the recorder's recursion boundary if the parent runs under it.
        if "DT_BUILD_RECORD_GATE_ACTIVE" in os.environ:
            env["DT_BUILD_RECORD_GATE_ACTIVE"] = os.environ["DT_BUILD_RECORD_GATE_ACTIVE"]
        environment = patch.dict(os.environ, env, clear=True)
        environment.start()
        self.addCleanup(environment.stop)
        self.repo = base / "repo"
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.name", "Fixture")
        self.git("config", "user.email", "fixture@example.invalid")
        self.write(".gitignore", ".dt-build/\n")
        self.write(".ship.json", json.dumps({"gateCommand": COMMAND}))
        self.write("gate.py", "pass\n")
        self.write("suites.json", "{}")
        self.write("old.py", "old\n")
        self.live = self.commit("live-release")
        self.write("checked.py", "checked\n")
        self.gated = self.commit("earlier-successful-gate")
        self.tree = self.git("rev-parse", "HEAD^{tree}")
        self.write("fix.py", "fix\n")
        self.candidate = self.commit("additional-fix")

    def git(self, *args: str) -> str:
        return subprocess.run(["git", "-C", str(self.repo), *args], check=True,
                              capture_output=True, text=True).stdout.strip()

    def write(self, name: str, text: str) -> None:
        path = self.repo / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def commit(self, name: str) -> str:
        self.git("add", ".")
        self.git("commit", "-qm", name)
        return self.git("rev-parse", "HEAD")

    def record(self, name: str = "good", **fields: object) -> Path:
        snapshot = dict(sha=self.gated, tree_hash=self.tree, status="")
        gate = dict(sha=self.gated, tree_hash=self.tree, command=COMMAND,
                    result="PASS", exit_code=0, clean=True, scope="release",
                    contract_paths=CONTRACTS, before=snapshot, after=snapshot,
                    contract_snapshot=MODULE.dependency_snapshot(
                        self.repo, self.gated, MODULE.contract_paths(CONTRACTS)))
        gate.update(fields)
        # Unit fixtures describe real committed snapshots; integration cases below
        # obtain all fields exclusively from the executable producer.
        if "sha" in fields and fields.get("result", "PASS") == "PASS":
            gate["before"] = gate["after"] = dict(sha=gate["sha"], tree_hash=gate["tree_hash"], status="")
            gate["contract_snapshot"] = MODULE.dependency_snapshot(
                self.repo, gate["sha"], MODULE.contract_paths(CONTRACTS))
        path = self.repo / ".dt-build" / name / "final-integration.json"
        self.write(str(path.relative_to(self.repo)), json.dumps({"gate": gate}))
        return path

    def resolve(self, **kwargs: object) -> dict:
        return MODULE.resolve_scope(self.repo, COMMAND, "release", CONTRACTS, **kwargs)

    def assertFull(self, result: dict) -> None:
        self.assertTrue(result["full_test"], result)
        self.assertIsNone(result["gate_scope_base"]["sha"])
        self.assertIn("checked.py", result["changed_paths"])

    def test_success_excludes_checked_changes_instead_of_live_release(self) -> None:
        self.record()
        result = self.resolve()
        self.assertEqual(result["gate_scope_base"]["sha"], self.gated)
        self.assertEqual(result["changed_paths"], ["fix.py"])
        # Original failure: a live-release diff reselects the already checked module.
        self.assertIn("checked.py", self.git("diff", "--name-only", self.live).splitlines())

    def test_nearest_ancestor_ignores_timestamp_and_path_order(self) -> None:
        self.record("z-old", sha=self.live, tree_hash=self.git("rev-parse", f"{self.live}^{{tree}}"))
        self.record("a-new", sha=self.candidate, tree_hash=self.git("rev-parse", "HEAD^{tree}"))
        self.record()
        self.assertEqual(self.resolve()["gate_scope_base"]["sha"], self.candidate)

    def test_no_record_requires_full_testing(self) -> None:
        self.assertFull(self.resolve())

    def test_failed_gate_cannot_supply_base(self) -> None:
        self.record(result="FAIL", exit_code=1)
        self.assertFull(self.resolve())

    def test_nonzero_exit_cannot_hide_behind_pass(self) -> None:
        self.record(exit_code=1)
        self.assertFull(self.resolve())

    def test_invalid_exit_types_rejected(self) -> None:
        for value in (False, "0", None):
            with self.subTest(value=value):
                self.record(exit_code=value)
                self.assertFull(self.resolve())

    def test_failure_for_same_commit_overrides_conflicting_success(self) -> None:
        self.record()
        self.record("failure", result="FAIL", exit_code=1)
        self.assertFull(self.resolve())

    def test_newer_failure_keeps_older_base_and_retests_failed_changes(self) -> None:
        self.record()
        self.record("failure", sha=self.candidate, result="FAIL", exit_code=1)
        self.assertEqual(self.resolve()["changed_paths"], ["fix.py"])

    def test_malformed_or_legacy_records_require_full_testing(self) -> None:
        for value in ("{broken", "[]", '{"gate":null}', '{"gate":{"result":"PASS"}}'):
            with self.subTest(value=value):
                self.write(".dt-build/bad/final-integration.json", value)
                self.assertFull(self.resolve())

    def test_incompatible_command_scope_and_contract_rejected(self) -> None:
        for fields in (dict(command="other"), dict(scope="unit-only"),
                       dict(contract_paths=["gate.py"]), dict(contract_paths=[])):
            with self.subTest(fields=fields):
                self.record(**fields)
                self.assertFull(self.resolve())

    def test_tree_mismatch_rejected(self) -> None:
        self.record(tree_hash=self.git("rev-parse", "HEAD^{tree}"))
        self.assertFull(self.resolve())

    def test_uncommitted_snapshot_rejected(self) -> None:
        self.record(clean=False)
        self.assertFull(self.resolve())

    def test_missing_clean_attestation_rejected(self) -> None:
        path = self.record()
        record = json.loads(path.read_text())
        del record["gate"]["clean"]
        path.write_text(json.dumps(record))
        self.assertFull(self.resolve())

    def test_movable_ref_rejected(self) -> None:
        self.record(sha="main")
        self.assertFull(self.resolve())

    def test_sibling_and_future_commits_rejected(self) -> None:
        self.git("checkout", "-qb", "sibling", self.live)
        self.write("sibling.py", "sibling")
        sibling = self.commit("sibling")
        tree = self.git("rev-parse", "HEAD^{tree}")
        self.git("checkout", "-q", "main")
        self.record(sha=sibling, tree_hash=tree)
        self.assertFull(self.resolve())
        self.record(sha=self.candidate, tree_hash=self.git("rev-parse", "HEAD^{tree}"))
        self.git("checkout", "-q", "--detach", self.gated)
        self.assertFull(self.resolve())

    def test_staged_unstaged_untracked_deleted_and_rename_included(self) -> None:
        self.record()
        self.write("checked.py", "working\n")
        self.write("staged.py", "staged\n")
        self.git("add", "staged.py")
        self.write("new\nfile.py", "untracked\n")
        self.git("mv", "old.py", "renamed.py")
        self.assertEqual(self.resolve()["changed_paths"],
                         ["checked.py", "fix.py", "new\nfile.py", "old.py", "renamed.py", "staged.py"])

    def test_changed_committed_contract_invalidates_record(self) -> None:
        self.record()
        self.write("suites.json", '{"changed":true}')
        self.commit("changed-suite-map")
        self.assertFull(self.resolve())

    def test_working_contract_changes_invalidate_record(self) -> None:
        self.record()
        self.write("gate.py", "new gate")
        self.assertFull(self.resolve())
        self.git("add", "gate.py")
        self.assertFull(self.resolve())

    def test_untracked_contract_directory_member_invalidates_record(self) -> None:
        self.record(contract_paths=[*CONTRACTS, "maps"])
        self.write("maps/new.json", "{}")
        result = MODULE.resolve_scope(self.repo, COMMAND, "release", [*CONTRACTS, "maps"])
        self.assertFull(result)

    def test_ship_config_command_mismatch_errors_instead_of_empty_diff(self) -> None:
        self.write(".ship.json", '{"gateCommand":"different"}')
        with self.assertRaisesRegex(ValueError, "differs"):
            self.resolve()

    def test_invalid_contract_paths_error(self) -> None:
        for value in ([], ["../gate.py"], ["/tmp/gate.py"], [":(glob)*"], ["literal:colon"], ["."]):
            with self.subTest(value=value), self.assertRaises(ValueError):
                MODULE.resolve_scope(self.repo, COMMAND, "release", value)

    def test_failed_integration_cannot_supply_base(self) -> None:
        path = self.record()
        record = json.loads(path.read_text())
        record["result"] = "BLOCKED"
        path.write_text(json.dumps(record))
        self.assertFull(self.resolve())

    def test_explicit_external_record_and_nested_working_directory(self) -> None:
        path = self.record()
        external = self.repo / ".git" / "external.json"
        path.rename(external)
        nested = self.repo / "nested"
        nested.mkdir()
        result = MODULE.resolve_scope(nested, COMMAND, "release", CONTRACTS, [external])
        self.assertEqual(result["changed_paths"], ["fix.py"])

    def test_cli_is_read_only_and_returns_json(self) -> None:
        self.record()
        before = self.git("status", "--porcelain")
        proc = subprocess.run([sys.executable, str(SCRIPT), "--working-tree", str(self.repo),
                               "--command", COMMAND, "--scope", "release",
                               "--contract-path", "gate.py", "--contract-path", "suites.json"],
                              capture_output=True, text=True)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(json.loads(proc.stdout)["changed_paths"], ["fix.py"])
        self.assertEqual(self.git("status", "--porcelain"), before)

    def test_stock_invocation_without_scratch_override_uses_owned_default(self) -> None:
        # Run an existing native Git + resolver case exactly as the stock harness
        # invokes unittest, but with HOME/cache wholly inside the parent's fixture.
        home = Path(self.temp.name) / "stock-home"
        home.mkdir()
        env = dict(os.environ, HOME=str(home), USERPROFILE=str(home),
                   XDG_CACHE_HOME=str(home / ".cache"),
                   XDG_CONFIG_HOME=str(home / ".config"),
                   XDG_DATA_HOME=str(home / ".local/share"))
        env.pop("DT_GATE_TEST_SCRATCH", None)
        self.assertNotIn("DT_GATE_TEST_SCRATCH", env)
        self.assertEqual(env["PATH"], str(Path(self.temp.name) / "bin"))
        self.assertEqual(env["GIT_CONFIG_NOSYSTEM"], "1")
        self.assertEqual(env["GIT_CONFIG_GLOBAL"], os.devnull)
        self.assertEqual(env["GIT_TEMPLATE_DIR"], str(Path(self.temp.name) / "templates"))
        # clear=True in setUp supplies only fixture state, never credentials,
        # profiles, model clients, SSH agents, deploy config or external PATHs.
        self.assertFalse(any(key in env for key in (
            "SSH_AUTH_SOCK", "GIT_SSH", "GIT_SSH_COMMAND", "GIT_CONFIG_COUNT",
            "OPENAI_API_KEY", "ANTHROPIC_API_KEY", "AZURE_CONFIG_DIR", "CODEX_HOME")))
        completed = subprocess.run(
            [PYTHON, "-B", str(Path(__file__).resolve()),
             "GateScopeTests.test_cli_is_read_only_and_returns_json"],
            capture_output=True, text=True, env=env)
        self.assertEqual(completed.returncode, 0, completed.stdout + completed.stderr)
        self.assertIn("Ran 1 test", completed.stderr)
        default = home / ".cache/danny-skills-tests/gate-scope"
        self.assertTrue(default.is_dir())
        self.assertTrue(default.is_relative_to(Path(self.temp.name)))
        self.assertFalse(any(part.is_symlink() for part in [default, *default.parents]))
        self.assertEqual(list(default.iterdir()), [])  # per-test cleanup really ran

    def produce(self, command: str = COMMAND, output: Path | None = None,
                scope: str = "release", gate_config: str | None = None,
                contracts: list[str] | None = None) -> subprocess.CompletedProcess:
        selection = [] if gate_config is None else ["--gate-config", gate_config]
        dependencies = [arg for path in (contracts or CONTRACTS) for arg in ("--contract-path", path)]
        return subprocess.run(
            [sys.executable, str(PRODUCER), "--working-tree", str(self.repo),
             "--command", command, "--scope", scope, *dependencies,
             "--output", str(output or self.output), *selection],
            capture_output=True, text=True)

    def selected_config(self, name: str = "gates/milestone.json", command: str = COMMAND) -> str:
        self.write(name, json.dumps({"scope": "milestone", "gateCommand": command}))
        self.commit("declare-milestone-gate")
        return name

    def selected_resolve(self, config: str, command: str = COMMAND, scope: str = "milestone",
                         contracts: list[str] | None = None) -> dict:
        # CLI as well as real producer execution; no fabricated selected records.
        dependencies = [arg for path in (contracts or CONTRACTS) for arg in ("--contract-path", path)]
        proc = subprocess.run(
            [PYTHON, str(SCRIPT), "--working-tree", str(self.repo), "--command", command,
             "--scope", scope, "--gate-config", config, *dependencies],
            capture_output=True, text=True)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return json.loads(proc.stdout)

    def test_explicit_milestone_pass_does_not_replace_failing_normal_release(self) -> None:
        selected_command = COMMAND.replace("gate.py;", "gate.py --milestone;")
        self.write("gate.py", "import sys\nfrom pathlib import Path\n"
                   "Path('.dt-build/executions').open('a').write(' '.join(sys.argv[1:])+'\\n')\n"
                   "raise SystemExit(0 if '--milestone' in sys.argv or "
                   "Path('.dt-build/release-ready').exists() else 23)\n")
        config = self.selected_config(command=selected_command)
        # Original red: unchanged default binding refuses the milestone command.
        self.assertNotEqual(self.produce(command=selected_command).returncode, 0)
        self.assertFalse(self.output.exists())
        self.assertNotEqual(self.produce().returncode, 0)
        self.assertEqual(json.loads(self.output.read_text())["gate"]["exit_code"], 23)
        # New green: explicitly selected, committed milestone contract really runs.
        completed = self.produce(command=selected_command, scope="milestone", gate_config=config)
        self.assertEqual(completed.returncode, 0, completed.stderr)
        gate = json.loads(self.output.read_text())["gate"]
        self.assertEqual(gate["scope"], "milestone")
        self.assertEqual(gate["gate_config"]["path"], config)
        self.assertIn(".ship.json", gate["contract_paths"])
        self.assertIn(config, gate["contract_snapshot"])
        self.assertEqual(gate["sha"], self.git("rev-parse", "HEAD"))
        self.assertEqual(gate["before"], gate["after"])
        self.assertTrue(self.resolve()["full_test"])
        # Selection cannot override release, even with a passing selected record.
        self.assertNotEqual(self.produce(scope="release", gate_config=config).returncode, 0)
        self.assertNotEqual(self.produce().returncode, 0)
        self.assertEqual(json.loads(self.output.read_text())["gate"]["exit_code"], 23)
        self.write(".dt-build/release-ready", "fixture readiness only\n")
        completed = self.produce()
        self.assertEqual(completed.returncode, 0, completed.stderr)
        final = json.loads(self.output.read_text())["gate"]
        self.assertEqual(final["scope"], "release")
        self.assertIsNone(final["gate_config"])
        self.assertEqual(final["command"], COMMAND)
        self.assertEqual((self.repo / ".dt-build/executions").read_text().splitlines(),
                         ["", "--milestone", "", ""])

    def test_selected_identity_paths_bytes_scope_and_current_head_are_binding(self) -> None:
        first = self.selected_config("gates/first.json")
        second = self.selected_config("gates/second.json")
        contracts = [*CONTRACTS, first, second]
        self.assertEqual((self.repo / first).read_bytes(), (self.repo / second).read_bytes())
        completed = self.produce(scope="milestone", gate_config=first, contracts=contracts)
        self.assertEqual(completed.returncode, 0, completed.stderr)
        result = self.selected_resolve(first, contracts=contracts)
        self.assertTrue(result["already_gated"])
        self.assertTrue(result["full_test"])
        self.assertEqual(result["changed_paths"], [])
        # Same command and bytes under another config path cannot reuse evidence.
        result = self.selected_resolve(second, contracts=contracts)
        self.assertIsNone(result["gate_scope_base"]["sha"])
        self.assertTrue(result["full_test"])
        self.assertIsNone(self.resolve()["gate_scope_base"]["sha"])
        # Same scope/command without selection also cannot reuse selected evidence.
        default = MODULE.resolve_scope(self.repo, COMMAND, "milestone", contracts)
        self.assertIsNone(default["gate_scope_base"]["sha"])
        self.write("later.py", "later\n")
        self.commit("later-change")
        result = self.selected_resolve(first, contracts=contracts)
        self.assertFalse(result["full_test"])
        self.assertEqual(result["changed_paths"], ["later.py"])

    def test_default_record_and_other_config_failure_cannot_authorize_or_poison_selection(self) -> None:
        first = self.selected_config("gates/first.json")
        second = self.selected_config("gates/second.json")
        contracts = [*CONTRACTS, first, second]
        self.write("gate.py", "import json,os\n"
                   "identity=json.loads(os.environ['DT_BUILD_GATE_SCOPE_JSON'])['gate_config']\n"
                   "raise SystemExit(9 if identity and identity['path']=='gates/second.json' else 0)\n")
        self.commit("identity-aware-fixture-gate")
        completed = self.produce(scope="milestone", contracts=contracts)
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertIsNone(self.selected_resolve(first, contracts=contracts)["gate_scope_base"]["sha"])
        first_record = self.repo / ".dt-build/first/final-integration.json"
        second_record = self.repo / ".dt-build/second/final-integration.json"
        completed = self.produce(scope="milestone", gate_config=first, contracts=contracts, output=first_record)
        self.assertEqual(completed.returncode, 0, completed.stderr)
        self.assertNotEqual(self.produce(scope="milestone", gate_config=second, contracts=contracts,
                                        output=second_record).returncode, 0)
        self.assertTrue(self.selected_resolve(first, contracts=contracts)["already_gated"])
        self.assertIsNone(self.selected_resolve(second, contracts=contracts)["gate_scope_base"]["sha"])

    def test_selected_config_change_or_legacy_identity_invalidates_real_record(self) -> None:
        config = self.selected_config()
        self.assertEqual(self.produce(scope="milestone", gate_config=config).returncode, 0)
        saved = json.loads(self.output.read_text())
        # Removing new identity cannot make a legacy record authorize selection.
        del saved["gate"]["gate_config"]
        self.output.write_text(json.dumps(saved))
        self.assertIsNone(self.selected_resolve(config)["gate_scope_base"]["sha"])
        self.assertEqual(self.produce(scope="milestone", gate_config=config).returncode, 0)
        # Valid JSON and identical command; raw config identity still changed.
        self.write(config, json.dumps({"scope": "milestone", "gateCommand": COMMAND}, indent=2))
        self.commit("changed-config-bytes")
        self.assertIsNone(self.selected_resolve(config)["gate_scope_base"]["sha"])
        self.assertEqual(self.produce(scope="milestone", gate_config=config).returncode, 0)
        self.write(".ship.json", json.dumps({"gateCommand": COMMAND, "fixture": "changed"}))
        self.commit("changed-root-ship-dependency")
        self.assertIsNone(self.selected_resolve(config)["gate_scope_base"]["sha"])

    def test_selected_invalid_paths_refused_before_execution(self) -> None:
        self.write("gate.py", "raise RuntimeError('must never execute')\n")
        config = self.selected_config()
        for value in ("missing.json", "../escape.json", "/absolute.json", "gates/../milestone.json",
                      "gates\\milestone.json", "gates/a:b.json", "./gates/milestone.json",
                      "gates//milestone.json", ""):
            with self.subTest(path=value):
                completed = self.produce(scope="milestone", gate_config=value)
                self.assertNotEqual(completed.returncode, 0)
                self.assertFalse(self.output.exists())
        for scope in ("release", "Milestone", "milestone ", "unit"):
            with self.subTest(scope=scope):
                self.assertNotEqual(self.produce(scope=scope, gate_config=config).returncode, 0)
                self.assertFalse(self.output.exists())

    def test_selected_malformed_wrongscope_and_command_mismatch_refused(self) -> None:
        command_json = json.dumps(COMMAND)
        cases = [
            ("{broken", None), ("[]", None), ("null", None), ("{}", None),
            (json.dumps({"scope": "release", "gateCommand": COMMAND}), "needs scope milestone"),
            ('{"scope":"milestone","gateCommand":""}', None),
            ('{"scope":"milestone","gateCommand":17}', None),
            ('{"scope":"milestone","gateCommand":' + command_json + ',"extra":NaN}',
             "invalid JSON constant"),
            ('{"scope":"release","scope":"milestone","gateCommand":' + command_json + '}',
             "duplicate JSON keys"),
            ('{"scope":"milestone","gateCommand":"other","gateCommand":' + command_json + '}',
             "duplicate JSON keys"),
            (json.dumps({"scope": "milestone", "gateCommand": COMMAND + " "}), None),
        ]
        for payload, reason in cases:
            with self.subTest(payload=payload):
                self.write("gates/invalid.json", payload)
                self.commit("invalid-config")
                completed = self.produce(scope="milestone", gate_config="gates/invalid.json")
                self.assertNotEqual(completed.returncode, 0)
                if reason is not None:
                    self.assertIn(reason, completed.stderr)
                self.assertFalse(self.output.exists())

    def test_selected_untracked_staged_dirty_and_symlink_config_refused(self) -> None:
        config = "gates/milestone.json"
        self.write(config, json.dumps({"scope": "milestone", "gateCommand": COMMAND}))
        for stage in (False, True):
            if stage:
                self.git("add", config)
            self.assertNotEqual(self.produce(scope="milestone", gate_config=config).returncode, 0)
            self.assertFalse(self.output.exists())
        self.commit("committed-config")
        original = (self.repo / config).read_text()
        self.write(config, original + "\n")
        self.assertNotEqual(self.produce(scope="milestone", gate_config=config).returncode, 0)
        self.write(config, original)
        self.write("fix.py", "uncommitted\n")
        self.assertNotEqual(self.produce(scope="milestone", gate_config=config).returncode, 0)
        self.commit("restore-clean-candidate")
        (self.repo / "linked.json").symlink_to(config)
        (self.repo / "linked-dir").symlink_to("gates", target_is_directory=True)
        self.commit("tracked-symlinks")
        for selected in ("linked.json", "linked-dir/milestone.json"):
            with self.subTest(selected=selected):
                self.assertNotEqual(self.produce(scope="milestone", gate_config=selected).returncode, 0)
                self.assertFalse(self.output.exists())

    def test_selected_execution_dirty_config_or_moved_head_fails(self) -> None:
        config = self.selected_config()
        self.write("gate.py", f"from pathlib import Path\nPath({config!r}).write_text('{{}}')\n")
        self.commit("config-mutating-gate")
        self.assertNotEqual(self.produce(scope="milestone", gate_config=config).returncode, 0)
        self.assertEqual(json.loads(self.output.read_text())["gate"]["result"], "FAIL")
        self.write(config, json.dumps({"scope": "milestone", "gateCommand": COMMAND}))
        self.write("gate.py", f"import subprocess\nsubprocess.run([{str(GIT)!r},'commit','--allow-empty','-qm','moved'],check=True)\n")
        self.commit("head-moving-selected-gate")
        self.assertNotEqual(self.produce(scope="milestone", gate_config=config).returncode, 0)
        gate = json.loads(self.output.read_text())["gate"]
        self.assertEqual(gate["result"], "FAIL")
        self.assertNotEqual(gate["before"]["sha"], gate["after"]["sha"])

    @property
    def output(self) -> Path:
        return self.repo / ".dt-build" / "actual" / "final-integration.json"

    def test_producer_runs_gate_under_ram_scratch_when_configured(self) -> None:
        # Exercise the wrapper protocol with a fixture-local benign helper;
        # never enter the installed RAM allocator or its host/service state.
        tool = Path(self.temp.name) / "scratch-helper"
        tool.write_text(f"#!{PYTHON}\nimport os,subprocess,sys\n"
                        "from pathlib import Path\n"
                        "os.environ['RAM_SCRATCH_MODE']='disk'\n"
                        "os.environ['TMPDIR']=os.environ['RAM_SCRATCH_DISK_ROOT']\n"
                        "Path(os.environ['TMPDIR']).mkdir(parents=True,exist_ok=True)\n"
                        "raise SystemExit(subprocess.run(sys.argv[sys.argv.index('--')+1:]).returncode)\n")
        tool.chmod(0o700)
        self.write(".ship.json", json.dumps({"gateCommand": COMMAND, "scratch": {"mode": "auto", "capGb": 1}}))
        self.write("gate.py", "import os\nfrom pathlib import Path\n"
                   "Path('.dt-build/scratch.txt').write_text(os.environ.get('RAM_SCRATCH_MODE', '') + ' ' + os.environ['TMPDIR'])\n")
        self.commit("scratch-gate")
        scratch_root = Path(self.temp.name + " scratch")
        env = dict(os.environ, RAM_SCRATCH_TOOL=str(tool), RAM_SCRATCH_RAM_ROOT=str(scratch_root / "shm"),
                   RAM_SCRATCH_DISK_ROOT=str(scratch_root / "disk"), RAM_SCRATCH_STATE=str(scratch_root / "state"),
                   RAM_SCRATCH_SAMPLE_S="0")
        self.addCleanup(shutil.rmtree, scratch_root, True)
        (self.repo / ".dt-build").mkdir(exist_ok=True)
        completed = subprocess.run(
            [sys.executable, str(PRODUCER), "--working-tree", str(self.repo), "--command", COMMAND,
             "--scope", "release", "--contract-path", "gate.py", "--contract-path", "suites.json",
             "--output", str(self.output)], capture_output=True, text=True, env=env)
        self.assertEqual(completed.returncode, 0, completed.stderr)
        mode, tmp = (self.repo / ".dt-build" / "scratch.txt").read_text().split(" ", 1)
        self.assertIn(mode, ("ram", "disk"))
        self.assertTrue(tmp.startswith(str(scratch_root)))
        gate = json.loads(self.output.read_text())["gate"]
        self.assertEqual(gate["scratch"], {"mode": "auto", "cap_gb": 1})
        self.assertEqual(gate["result"], "PASS")

    def test_producer_to_resolver_next_commit_selects_only_subsequent_diff(self) -> None:
        # The actual gate consumes the producer's resolver output via its documented
        # environment input while the configured command remains byte-identical.
        self.write("gate.py", "import os\nfrom pathlib import Path\n"
                   "Path('.dt-build/executed.json').write_text(os.environ['DT_BUILD_GATE_SCOPE_JSON'])\n")
        gated = self.commit("executable-gate")
        self.output.parent.mkdir(parents=True)
        other = dict(result="PASS", verifier={"provenance": "kept"}, notes=["retained"], branch="main")
        self.output.write_text(json.dumps(other))
        completed = self.produce()
        self.assertEqual(completed.returncode, 0, completed.stderr)
        record = json.loads(self.output.read_text())
        for key, value in other.items():
            self.assertEqual(record[key], value)
        gate = record["gate"]
        self.assertEqual(gate["command"], COMMAND)
        self.assertEqual(gate["before"], gate["after"])
        self.assertEqual(gate["sha"], gated)
        self.assertEqual(gate["contract_snapshot"], MODULE.dependency_snapshot(
            self.repo, gated, MODULE.contract_paths(CONTRACTS)))
        self.assertTrue(json.loads((self.repo / ".dt-build/executed.json").read_text())["full_test"])
        self.write("subsequent.py", "new fix\n")
        self.commit("next-commit")
        result = self.resolve()
        self.assertFalse(result["full_test"], result)
        self.assertEqual(result["gate_scope_base"]["sha"], gated)
        self.assertEqual(result["changed_paths"], ["subsequent.py"])

    def test_oversized_scope_is_passed_by_file_without_env_overflow(self) -> None:
        # File Sorter AI-22: a >131072-byte scope string made Linux refuse to launch pwsh.
        self.write("gate.py", "import os, json\nfrom pathlib import Path\n"
                   "Path('.dt-build/executed.json').write_text(json.dumps(dict(\n"
                   "  inline='DT_BUILD_GATE_SCOPE_JSON' in os.environ,\n"
                   "  scope=Path(os.environ['DT_BUILD_GATE_SCOPE_FILE']).read_text())))\n")
        self.commit("file-gate")
        small = self.produce()
        self.assertEqual(small.returncode, 0, small.stderr)
        executed = json.loads((self.repo / ".dt-build/executed.json").read_text())
        record = json.loads(self.output.read_text())
        self.assertTrue(executed["inline"])
        self.assertEqual(json.loads(executed["scope"]), record["gate_scope"])
        self.assertEqual(record["gate"]["scope_env"], "inline_and_file")
        for index in range(1400):
            self.write(f"bulk/{'p' * 100}-{index:05d}.txt", "x\n")
        self.commit("bulk-paths")
        large = self.produce()
        self.assertEqual(large.returncode, 0, large.stderr)
        record = json.loads(self.output.read_text())
        executed = json.loads((self.repo / ".dt-build/executed.json").read_text())
        scope_text = Path(record["gate"]["scope_file"]).read_text()
        self.assertGreater(len(scope_text.encode()), 131072)
        self.assertFalse(executed["inline"])
        self.assertEqual(executed["scope"], scope_text)
        self.assertEqual(json.loads(scope_text), record["gate_scope"])
        self.assertEqual(record["gate"]["scope_env"], "file_only")
        self.assertEqual(record["gate"]["result"], "PASS")

    def test_produced_current_head_empty_delta_requires_full_final_checks(self) -> None:
        completed = self.produce()
        self.assertEqual(completed.returncode, 0, completed.stderr)
        result = self.resolve()
        self.assertTrue(result["already_gated"])
        self.assertTrue(result["full_test"])
        self.assertEqual(result["changed_paths"], [])
        self.assertEqual(result["gate_scope_base"]["reason"], "current-head-evidence-requires-validation")

    def test_failed_gate_replaces_old_pass_and_keeps_other_fields(self) -> None:
        self.write("gate.py", "import os\nraise SystemExit(7 if os.getenv('FIXTURE_GATE_FAIL') else 0)\n")
        self.commit("conditional-failure-gate")
        self.assertEqual(self.produce().returncode, 0)
        record = json.loads(self.output.read_text())
        record["verifier"] = {"keep": True}
        self.output.write_text(json.dumps(record))
        from unittest.mock import patch
        with patch.dict("os.environ", {"FIXTURE_GATE_FAIL": "1"}):
            completed = self.produce()
        self.assertNotEqual(completed.returncode, 0)
        record = json.loads(self.output.read_text())
        self.assertEqual(record["gate"]["exit_code"], 7)
        self.assertEqual(record["gate"]["result"], "FAIL")
        self.assertEqual(record["verifier"], {"keep": True})
        self.assertFull(self.resolve())

    def test_dirty_execution_cannot_produce_pass(self) -> None:
        self.write("gate.py", "from pathlib import Path\nPath('fix.py').write_text('dirty')\n")
        self.commit("dirtying-gate")
        self.assertNotEqual(self.produce().returncode, 0)
        gate = json.loads(self.output.read_text())["gate"]
        self.assertEqual(gate["before"]["status"], "")
        self.assertIn("fix.py", gate["after"]["status"])
        self.assertFalse(gate["clean"])
        self.assertFull(self.resolve())

    def test_head_move_during_execution_cannot_produce_pass(self) -> None:
        self.write("gate.py", f"import subprocess\nsubprocess.run([{str(GIT)!r},'commit','--allow-empty','-qm','moved'],check=True)\n")
        self.commit("moving-gate")
        self.assertNotEqual(self.produce().returncode, 0)
        gate = json.loads(self.output.read_text())["gate"]
        self.assertNotEqual(gate["before"]["sha"], gate["after"]["sha"])
        self.assertEqual(gate["after"]["status"], "")
        self.assertFalse(gate["clean"])
        self.assertFull(self.resolve())

    def test_producer_refuses_dirty_start_and_incompatible_command(self) -> None:
        self.assertNotEqual(self.produce(command="python3 wrong.py").returncode, 0)
        self.assertFalse(self.output.exists())
        self.write("fix.py", "uncommitted")
        self.assertNotEqual(self.produce().returncode, 0)
        self.assertFalse(self.output.exists())

    def test_produced_evidence_rejects_changed_config_and_snapshot(self) -> None:
        self.assertEqual(self.produce().returncode, 0)
        record = json.loads(self.output.read_text())
        record["gate"]["contract_snapshot"]["gate.py"] = "guessed"
        self.output.write_text(json.dumps(record))
        self.assertFull(self.resolve())
        self.assertEqual(self.produce().returncode, 0)
        self.write("suites.json", '{"changed": true}')
        self.commit("new-config")
        self.assertFull(self.resolve())

    def test_unignored_evidence_is_refused_and_resolver_is_conservative(self) -> None:
        self.record()
        self.write(".gitignore", "")
        self.git("add", ".gitignore")
        self.git("commit", "-qm", "unignore-evidence")
        self.assertNotEqual(self.produce().returncode, 0)
        result = self.resolve()
        self.assertTrue(result["full_test"])
        self.assertIn(".dt-build/good/final-integration.json", result["changed_paths"])

    def test_producer_refuses_tracked_symlink_and_metadata_outputs(self) -> None:
        tracked = self.repo / "suites.json"
        before = tracked.read_bytes()
        for output in (tracked, self.repo / ".git" / "evidence.json"):
            with self.subTest(output=output):
                self.assertNotEqual(self.produce(output=output).returncode, 0)
        self.assertEqual(tracked.read_bytes(), before)
        self.output.parent.mkdir(parents=True)
        self.output.symlink_to(tracked)
        self.assertNotEqual(self.produce().returncode, 0)
        self.assertEqual(tracked.read_bytes(), before)

    def test_recursive_producer_is_refused_through_gate(self) -> None:
        self.write("gate.py", f"import subprocess,sys\nraise SystemExit(subprocess.run([sys.executable, {str(PRODUCER)!r}, "
                   f"'--working-tree','.', '--command',{COMMAND!r}, '--scope','release', "
                   "'--contract-path','gate.py','--output','.dt-build/nested/final-integration.json']).returncode)\n")
        self.commit("indirect-recursion")
        self.assertNotEqual(self.produce().returncode, 0)
        self.assertIn("Recursive", self.output.with_suffix(".gate.log").read_text())
        self.assertFull(self.resolve())

    def test_powershell_semantics_match_actual_ship_step(self) -> None:
        # Load only the real runner function via the PowerShell AST. Never run
        # ship.ps1's main body (merge/push/deploy), nor a duplicate of the runner.
        ship = PRODUCER.parents[2] / "dt-ship" / "scripts" / "ship.ps1"
        harness = self.repo / ".dt-build/ship-runner.ps1"
        harness.parent.mkdir(parents=True)
        harness.write_text('''param($ShipScript, $CommandFile, $WorkingDirectory, $ResultFile)
$ErrorActionPreference = 'Stop'
$ast = [System.Management.Automation.Language.Parser]::ParseFile($ShipScript, [ref]$null, [ref]$null)
$runner = $ast.Find({ param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-ShipStep'
}, $true)
Invoke-Expression $runner.Extent.Text
function Get-Prop { param($Object, $Name) return $null }
$StepTimeouts = @{}
$StepLogDir = Join-Path $WorkingDirectory '.dt-build/ship-logs'
$state = @{ timings = @{} }
$result = Invoke-ShipStep -Step 'fixture' -Command ([IO.File]::ReadAllText($CommandFile)) -WorkingDirectory $WorkingDirectory
$result | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ResultFile -Encoding utf8
''', encoding="utf-8")
        snippets = [
            ("$label = 'PowerShell 雪'; Write-Output ($label.ToUpper() + ':' + (6 * 7)); exit 0",
             0, "POWERSHELL 雪:42"),
            ("python3 -c 'import sys; sys.exit(7)'; if ($LASTEXITCODE -ne 7) { throw 'lost exit' }; "
             "Write-Output \"native:$LASTEXITCODE\"; exit $LASTEXITCODE", 7, "native:7"),
            ("Write-Output 'before-throw'; throw 'PowerShell fixture failure'", 1, "before-throw"),
            ("pwsh -NoProfile -NonInteractive -Command 'exit 9'; exit $LASTEXITCODE", 9, ""),
            # EncodedCommand's implicit nonzero-native behavior must match too.
            ("python3 -c 'import sys; sys.exit(7)'", 1, ""),
        ]
        for command, code, marker in snippets:
            with self.subTest(command=command):
                self.write(".ship.json", json.dumps({"gateCommand": command}))
                self.commit("powershell-snippet")
                command_file = self.repo / ".dt-build/command.txt"
                command_file.write_text(command, encoding="utf-8")
                result_file = self.repo / ".dt-build/ship-result.json"
                actual = subprocess.run(
                    ["pwsh", "-NoProfile", "-NonInteractive", "-File", str(harness),
                     str(ship), str(command_file), str(self.repo), str(result_file)],
                    capture_output=True, text=True)
                self.assertEqual(actual.returncode, 0, actual.stderr)
                shipped = json.loads(result_file.read_text(encoding="utf-8-sig"))
                completed = self.produce(command=command)
                record = json.loads(self.output.read_text())
                gate = record["gate"]
                self.assertEqual(gate["command"], command)
                self.assertEqual(gate["exit_code"], shipped["ExitCode"])
                self.assertEqual(gate["exit_code"], code)
                self.assertEqual(gate["result"], "PASS" if code == 0 else "FAIL")
                self.assertEqual(completed.returncode, 0 if code == 0 else 1, completed.stderr)
                log = self.output.with_suffix(".gate.log").read_text()
                self.assertIn(marker, log)
                self.assertIn(marker, shipped["Output"])
                if "throw 'PowerShell fixture failure'" in command:
                    self.assertIn("PowerShell fixture failure", log)
                if code:
                    self.assertTrue(MODULE.resolve_scope(self.repo, command, "release", CONTRACTS)["full_test"])

    def fixture_app(self) -> Path:
        child = self.repo / ".dt-build/fixture-app"
        child.mkdir(parents=True)
        for args in (("init", "-q", "-b", "main"), ("config", "user.name", "Fixture"),
                     ("config", "user.email", "fixture@example.invalid")):
            subprocess.run(["git", "-C", str(child), *args], check=True, capture_output=True)
        (child / ".gitignore").write_text(".dt-build/\n")
        (child / ".ship.json").write_text(json.dumps({"gateCommand": COMMAND}))
        (child / "gate.py").write_text("print('nested fixture gate ran')\n")
        (child / "suites.json").write_text("{}")
        for args in (("add", "."), ("commit", "-qm", "fixture")):
            subprocess.run(["git", "-C", str(child), *args], check=True, capture_output=True)
        return child

    def test_nested_recorder_for_isolated_fixture_app_succeeds(self) -> None:
        child = self.fixture_app()
        def quote(value: object) -> str:
            return "'" + str(value).replace("'", "''") + "'"
        # A legitimate direct fixture invocation even names record-gate.py in the
        # configured command; substring checks must not reject it.
        command = (f"& {quote(sys.executable)} {quote(PRODUCER)} --working-tree {quote(child)} "
                   f"--command {quote(COMMAND)} --scope release --contract-path gate.py "
                   f"--contract-path suites.json --output {quote(child / '.dt-build/child/final-integration.json')}; "
                   "exit $LASTEXITCODE")
        self.write(".ship.json", json.dumps({"gateCommand": command}))
        self.commit("gate-with-isolated-fixture-app")
        completed = self.produce(command=command)
        self.assertEqual(completed.returncode, 0, completed.stderr + self.output.with_suffix(".gate.log").read_text())
        child_record = json.loads((child / ".dt-build/child/final-integration.json").read_text())
        self.assertEqual(child_record["gate"]["result"], "PASS")
        self.assertEqual(json.loads(self.output.read_text())["gate"]["result"], "PASS")
        self.assertTrue(MODULE.resolve_scope(child, COMMAND, "release", CONTRACTS)["already_gated"])

    def test_cross_app_cycle_and_output_collision_are_refused(self) -> None:
        child = self.fixture_app()
        for collision in (False, True):
            with self.subTest(output_collision=collision):
                target = self.repo
                output = self.repo / ".dt-build/cycle/final-integration.json"
                (child / "gate.py").write_text(
                    f"import subprocess,sys\nraise SystemExit(subprocess.run([sys.executable, {str(PRODUCER)!r}, "
                    f"'--working-tree',{str(target)!r}, '--command',{COMMAND!r}, '--scope','other-scope', "
                    f"'--contract-path','gate.py','--output',{str(output)!r}]).returncode)\n")
                if not collision:
                    subprocess.run(["git", "-C", str(child), "add", "."], check=True)
                    subprocess.run(["git", "-C", str(child), "commit", "-qm", "cycle"], check=True)
                child_output = self.output if collision else child / '.dt-build/cycle/final-integration.json'
                self.write("gate.py", f"import subprocess,sys\nraise SystemExit(subprocess.run([sys.executable, {str(PRODUCER)!r}, "
                           f"'--working-tree',{str(child)!r}, '--command',{COMMAND!r}, '--scope','release', "
                           f"'--contract-path','gate.py','--output',"
                           f"{str(child_output)!r}]).returncode)\n")
                self.commit("gate-with-cyclic-fixture-app" if not collision else "gate-with-output-collision")
                completed = self.produce()
                self.assertNotEqual(completed.returncode, 0)
                error_log = (self.output if collision else child_output).with_suffix(".gate.log").read_text()
                self.assertIn("Recursive", error_log)
                self.assertEqual(json.loads(self.output.read_text())["gate"]["result"], "FAIL")

    def test_explicit_roadmap_command_without_ship_json(self) -> None:
        self.git("rm", ".ship.json")
        self.commit("roadmap-only")
        self.assertEqual(self.produce().returncode, 0)
        self.write("subsequent.py", "fix")
        self.commit("later-fix")
        self.assertEqual(self.resolve()["changed_paths"], ["subsequent.py"])

    def test_producer_preserves_blocked_integration_decision(self) -> None:
        self.output.parent.mkdir(parents=True)
        self.output.write_text(json.dumps({"result": "BLOCKED", "notes": ["verifier pending"]}))
        self.assertEqual(self.produce().returncode, 0)
        record = json.loads(self.output.read_text())
        self.assertEqual(record["result"], "BLOCKED")
        self.assertEqual(record["notes"], ["verifier pending"])
        self.assertEqual(record["gate"]["result"], "PASS")
        self.assertFull(self.resolve())


if __name__ == "__main__":
    unittest.main()
