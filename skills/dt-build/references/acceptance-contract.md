# Acceptance Contract

Hard verification gate for every milestone dt-build executes. Replaces the prior "verify at the end" pattern with per-milestone verify-before-complete. Closes the failure class surfaced by the 2026-05-27 file-sorter learning-loop build, where a build was reported complete while load-bearing E2E coverage, the human-edit ingestion hook, the real ONNX embedding model, and the proposal state-machine guards were all missing or substituted with placeholders that nominally satisfied a thinner test.

## Per-milestone protocol

For a milestone adding or changing an external API client, also follow `fidelity-gates.md`: sample-derived
fixtures, sample paths in the brief, and a read-only live auth plus representative read contract check
before acceptance when credentials are available. The acceptance script consumes `External API Contracts`
rows and blocks missing samples, missing/failed live commands, or unavailable credentials with a named
residual. The semantic verifier checks complete client declarations against the diff.

For each milestone in the roadmap, in DAG order with load-bearing milestones first within a layer:

1. **Quote every verification check for the milestone.** Before writing any code, read **every** `CHK-MNN-*` row from the roadmap's `## Verification Manifest` section whose `milestone-id` matches the current milestone, and restate each procedure text verbatim in the milestone's `build-decision-log` entry. A milestone with three checks gets three quoted procedure blocks; the gate evaluates all of them.
2. **Quote the acceptance checks** for the same `mNN` from the `## Milestones` table.
3. **Build the chunk.** Per the existing build steps (assemble Codex prompt → verify → run).
4. **Run every verification check** named in step 1.
   - If a check names a test file path, the file must exist in the working tree.
   - If a check names a `pytest` command, that exact command must run and exit 0.
   - If a check names a script, that script must run and produce its named output artifact.
   - Every check must pass on its own merits. A milestone with three checks where two pass and one fails is `BLOCKED`, not `PASS`.
   - Also run the exact gate declared per milestone in `gate-scope.md`: default root ship release
     coverage, or explicitly approved `milestone` scope with its committed `--gate-config`. Require
     actual PASS/integer-zero exit on the current SHA and retain scope/config path/hash evidence.
     Selected milestone PASS means complete declared build coverage, including independent module
     and isolated migration acceptance, with every existing artifact/verifier rule. It makes no
     production release parity/readiness claim. Never relabel a failing or unrun gate pending/PASS.
5. **Run the deterministic gates** (in this order):
   - `<skill>/scripts/verify-milestone-acceptance.ps1` — pools **every** verification-manifest row whose `milestone-id` matches the requested milestone, confirms every artifact named across all of those checks exists in the working tree, and (with `-RunTests`) runs every named test command and folds every exit code into the verdict. JSON output exposes a `verification_checks` array with per-check `check_id`, `procedure_text`, `artifacts_named`, `artifacts_missing`, `commands_named`, `command_results`, and `blockers`; top-level `status` is the rolled-up view and is `PASS` only when every check's blockers are empty.
   - `<skill>/scripts/check-downgrade-language.ps1` — scans the milestone's commit message, build-decision-log entry, and any per-chunk Codex output for banned phrases (see below).
6. **Mark the milestone status** using the four-axis split:
   - `implemented` — the append-only acceptance row records a non-empty milestone commit SHA. The verifier never guesses this value.
   - `tested` — the verification command ran and exited 0.
   - `accepted` — every named artifact exists, every named command passed, no downgrade phrase fired.
   - `status` — `PASS` only when all three are true; otherwise `BLOCKED` with a list of named blockers.

**A milestone in any non-PASS state blocks every dependent milestone from starting**, regardless of the verify/fix loop budget. The two-attempt budget per milestone still governs how many times a chunk can be rebuilt; once the budget is exhausted in `BLOCKED` state, the milestone is escalated and dependent milestones do not start.

## Final ledger (replaces the build summary)

### Moved paths and failure evidence

Acceptance scans renamed/deleted paths against the milestone's pre-build commit. Try nonempty `start_commit` values from `-BuilderReportPath` provenance, then `-ProvenancePath`; an explicit `-BaseRef` takes priority. Require a boundary only for write-mode milestones (`write_mode: true` in current provenance, or `-WriteMode` for direct callers). Read-only and older provenance without a start commit skip the scan. Inspect-only runs without provenance retain artifact-only inspection; non-git artifacts have no diff to scan. Every scan error becomes a JSON blocker. Ledger revalidation passes `-SkipMovedPathCheck`: current checks run again, but later milestone deletions cannot change an earlier milestone's moved-path verdict.

The scan matches whole path tokens across tracked and nonignored untracked text in every language. Letters, digits, underscores, dots, slashes, backslashes and hyphens extend a token, so `src/a.json` does not match `src/a.js`. Searches and exclusions are repo-top relative even for a nested `-WorkingTree`. Exclude the old file and detected rename destination. Historical defaults are `**/CHANGELOG*`, `**/history/**`, `**/_history/**`, `**/_archive/**`, `**/design/**`, `**/designs/**`, `**/plans/**`, `**/_planning/**`, `**/design-*.md`, and `**/plan-*.md`. Add repo-relative glob exclusions with `-MovedPathExclude`; other active documentation remains eligible. Remaining consumers block acceptance with file/line hits.

Named commands retain complete stdout/stderr in log files under `DT_BUILD_LOG_DIR` or the run folder's `acceptance-logs` directory. JSON exposes `stdout_path`, `stderr_path` and tails bounded to 20 lines and 4,000 characters per stream. Failures emit the command, log paths and bounded tails to stderr even when JSON stdout is piped to a file. dt-job records failing invocations in stderr.log. Keep the logs with gate evidence.

For each named verification command, record a baseline from an immutable export of the resolved default branch (remote HEAD, then an existing local main/master). Run the same command on that export. Identical nonzero exit codes and complete output fingerprints satisfy the baseline floor with an explicit note; retain both raw results and the baseline commit. Normalize only source-root identity, ANSI formatting and line endings. Never compare tails or failure counts. Recompute saved fingerprints from both retained streams and stored source roots whenever validating a baseline pass; missing or changed logs block it. Changed or added failures, setup/infrastructure errors, timeouts, missing artifacts and unavailable baselines receive no waiver. Variable output conservatively blocks until investigated. This floor requires no director downgrade. Run-folder artifacts such as `replay/replay-report.md` resolve relative to `-RunFolder`, defaulting to the roadmap's folder.

Keep disposable exports, source copies and test scratch under `~/.cache/<run>/` (dt-build baseline exports use `~/.cache/build-acceptance-gates/`). Never place scratch in synced planning folders. Preserve logs/reports in the owning workstation's `_audits` or retained run evidence. Clean only scratch created by the current invocation.

Render all Design Coverage `out-of-build` rows as the go-live checklist (owner and reason included),
and carry it to switch-on. A human/session must record completion evidence before enabling the system.

Every dt-build run produces a milestone acceptance ledger as both `.md` and `.html` artifacts (`build-acceptance-ledger.{md,html}` in the run folder), one row per milestone, with the four-axis split above plus a blockers column. The ledger is the final answer. A build that ships a freeform summary instead of a ledger has not honored this contract.

The normal final ledger renders `acceptance-rows.jsonl`; it does not rerun every milestone test. Each row is
written immediately after acceptance and carries the milestone commit plus test/artifact/model provenance,
including the model-selection reason and canonical disclosure line for each accepted builder and verifier.
Finalize while the integration repository and accepted commits are still reachable; the retained ledger then
preserves the original verdict when a disposable environment is removed. A later re-render fails closed when
it cannot resolve the recorded commit. `-RunTests` is an explicit current-state revalidation mode that writes
`build-acceptance-revalidation.{md,html}`, not the normal finalization path. Missing rows or missing
commit SHAs are `BLOCKED`, never inferred as implemented. Only the exact stored status `PASS` is a clean
pass; compound labels such as `PASS_WITH_RUN_STOP` remain `BLOCKED` until a fresh acceptance row supersedes them.
When a row names a dispatch, missing, unfinished, unreadable or mismatched provenance makes router acceptance
unknown and blocks a clean PASS in both ledger modes. Retain the reason in both rendered formats and the
console summary. Revalidation never writes a dispatch verdict. Keep verifier stderr in a separate retained
log: baseline failures can emit diagnostics while the candidate and its structured result pass.

## Acceptance row schema

Write every row with `<skill>/scripts/append-acceptance-row.ps1`; it validates, then appends one line, and refuses
invalid rows. Required: `milestone_id`; full 40/64-hex `commit_sha`; boolean `accepted`; `status` of `PASS`,
`APPROVED_DOWNGRADE` or `BLOCKED` (accepted true only with PASS/APPROVED_DOWNGRADE, and the reverse);
`tests` text or `checks` records; non-empty `command_results`, all exit 0 or carrying evidenced identical default-branch failures when `status` is `PASS`; and
`dispatch_id` with `provenance_path` together or neither. Plus the provenance fields listed in SKILL.md step 6.g.
`-Audit` reports each existing line as `current`, `legacy` or `invalid` without writing.

The file is append-only history. A correction appends a superseding row; earlier rows stay byte-for-byte.
The ledger and router outcomes read the last row per milestone or dispatch, so several rows carrying one
`dispatch_id` and the same evidence count as one result, never several.

A **legacy row** lacks `status` (written before `status` joined the writer contract). The ledger renders it
`RECORD_INCOMPLETE`, not PASS and not a test failure, and names the missing fields plus what the original
gate output (`milestones/<mid>/acceptance.json`) says, with its hash. It never infers acceptance from that
output or from the current release, and it never writes a router verdict into the builder's provenance for
that row; router outcomes treat the row as unknown. Resolve by appending a schema-valid row built from the
original evidence, or leave it incomplete. A milestone with no row at all stays `BLOCKED`.

## Milestone scope lock and discovered enhancements

The scope contract is symmetric: a milestone must produce everything the roadmap names (the gate above) and
nothing the roadmap does not. Builder prompts forbid speculative abstraction, unrequested features, and extra
files; the semantic verifier flags diff content beyond the milestone's named artifacts and stated scope as an
out-of-scope finding. Overbuilding is a defect, not a bonus — it is the overengineering the tiered-model
routing exists to prevent.

Discoveries are not suppressed, they are rerouted: each chunk report carries a `DISCOVERED_ENHANCEMENTS`
field for anything noticed but not built. At each milestone boundary (SKILL.md step 6.j) the orchestrator
triages these on operational necessity vs. time: an item the built system cannot operate correctly without
becomes an addendum chunk — run through the normal prompt/verify/acceptance chain — before the next
milestone; everything that can wait for a next version lands in `<run-folder>/deferred-findings.md` with a
one-line reason. The final ledger surfaces that file as an informational "Deferred / Next Version" section.
Release-time findings (final combined review, final milestone, dt-ship) land in the same file under
`## Known issues` via `<danny-skills>/scripts/release-triage.ps1`; only critical findings block
(`review-fix-loop.md` section 7).
The orchestrator owns these calls and records each one in the build-decision-log; Danny is not consulted
per item.

## Downgrade language ban

The following phrases trigger an automatic `BLOCKED` status when found in milestone notes, commit messages, build review files, or per-chunk Codex output (case-insensitive substring match, run by `<skill>/scripts/check-downgrade-language.ps1`):

- `compatible fallback`
- `deterministic fallback`
- `hash fallback`
- `production can replace`
- `verifier passes` (when paired with any artifact-missing language)
- `contract stable`
- `scaffold implementation`
- `thinner test`
- `consolidated test` (when used to justify fewer files than the roadmap names)
- `placeholder until`
- `mocked acceptance`
- `happy path only`
- `for now` co-occurring with `later` in the same paragraph
- `partial verifier`
- `compatible with deterministic`

These phrases were calibrated against the file-sorter learning-loop post-mortem; they are the verbal signatures of "I substituted something thinner without flagging it as a downgrade." False positives are acceptable — Danny can override per-milestone by adding `downgrade_approved_by: <upn>` with a short rationale to the milestone's `build-decision-log` entry. The ledger surfaces approved downgrades as annotations rather than blockers.

## Downgrade approval (and spec-relaxation approval)

When a milestone is genuinely BLOCKED but the blocker is a spec the operator chooses to relax — or when a
semantic limitation exists that the machine verifier cannot encode — Danny can approve the downgrade without
faking the implementation.

**Mechanism (wired in `<skill>/scripts/build-acceptance-ledger.ps1`):**

1. In the run folder's `build-decision-log.md`, find the milestone's `## M<NN>` section.
2. On a line of its own, add:
   ```
   downgrade_approved_by: danny
   rationale: <one-line plain-language explanation>
   ```
3. Re-run `<skill>/scripts/build-acceptance-ledger.ps1`. With a valid acceptance row and commit SHA, the ledger marks
   the milestone `APPROVED_DOWNGRADE` and surfaces the approver/rationale plus any machine blockers. The marker
   must name `danny` exactly and include a non-empty rationale. An approval never waives missing implementation
   evidence.

**`APPROVED_DOWNGRADE` is not `PASS`.** It is a third status that says "the gate caught a genuine spec violation and the operator owns the exception in writing." The build summary breaks it out separately so it stays visible in audit. A build with all milestones at `PASS` is the clean outcome; a build with one `APPROVED_DOWNGRADE` row is shipped-with-receipts. A build with even one `BLOCKED` row is not shipped.

If the downgrade has knock-on effects on a dependent milestone, the dependent milestone runs on its own merits — the approval does not cascade. Each milestone's status is computed independently against its own verification check.

## Load-bearing E2E ordering

Milestones flagged by `<skill>/scripts/identify-load-bearing.ps1` get their verification tests written and run **before** any non-load-bearing milestone that depends on them is marked complete. Criteria the script uses (case-insensitive substring match on the milestone's name, acceptance-checks text, and verification-check procedure text):

- `load-bearing` / `load bearing`
- `gate` (as standalone word)
- `publish` (as verb in the procedure)
- `persistence` / `persists`
- `runtime flip`
- `end-to-end` / `E2E` / `e2e`
- `critical path`
- `production acceptance`
- `cut over` / `cutover`
- `rollback`
- `security boundary`

The DAG still governs build order; this rule applies **within a DAG layer**: when multiple milestones become unblocked at the same time, the load-bearing one is built first. Its `accepted` status must be `YES` before any dependent non-load-bearing milestone's chunk is assembled.

## Test-count parity

The roadmap's Verification Manifest names test files explicitly (e.g., `pytest tests/backend/test_external_text_contract.py`). Before the build is marked complete, every named test file across **every** verification-manifest row for the milestone must exist in the working tree. The gate evaluates each CHK-* row independently — a milestone with three named checks gets three independent presence + command-exit checks, and the milestone is `PASS` only when all three are clean. The ledger surfaces missing files per milestone via the rolled-up `artifacts_missing` column and exposes the per-check breakdown (which check each missing artifact belongs to) in the HTML ledger's Verification Check Detail section.

**Calibration event (2026-05-27 db-durability build at file-sorter):** before v2.4.0, the gate took `Select-Object -First 1` against the verification rows for a milestone and silently skipped every check after the first. The M02 acceptance row reported PASS by running only `CHK-M02-POPULATED-UPGRADE`; `CHK-M02-ROLLBACK` and `CHK-M02-STALE-V11-REGRESSION` were ignored despite being load-bearing in the roadmap. v2.4.0 pools every matching row and runs all named commands.

If the build consolidated multiple named test files into one combined file (and that combined file's pytest run passes), the ledger row's `accepted` column is `YES` only when Danny has approved the consolidation in writing in the build-decision-log (`consolidation_approved_by: danny` with a short rationale); otherwise the milestone is `BLOCKED` with `consolidation_not_approved` as the blocker.

## Sequencing inside SKILL.md step 6

dt-build's "Execute milestones" step calls the deterministic gates in this order, per milestone:

1. Quote acceptance check from roadmap (manual restatement in build-decision-log).
2. Assemble + verify + run the Codex prompt (existing build chain).
3. `<skill>/scripts/verify-milestone-acceptance.ps1 -RoadmapPath <r> -MilestoneId mNN -WorkingTree <wt> -RunTests` → must return `PASS`. On `BLOCKED`, escalate within the two-attempt budget.
4. `<skill>/scripts/check-downgrade-language.ps1 -Path <milestone-notes-dir> -Json` → must return exit 0. Any nonzero exit is a blocker unless explicitly approved.
5. Append milestone row to the ledger (`<skill>/scripts/build-acceptance-ledger.ps1` is a one-shot wrapper at run end, but per-milestone the rows are accumulated in `acceptance-rows.jsonl`).
6. Rewrite the pipeline checkpoint `_build-state.md` in the project's planning folder (SKILL.md step 6.h; canonical shape: `skills/dt-pipeline/templates/build-state-template.md`).
7. Move to next milestone (DAG order, load-bearing first within a layer).

When the build completes (or stops at the verify/fix budget cap), `<skill>/scripts/build-acceptance-ledger.ps1` produces the final ledger. `build-run-review.html` is generated only when Danny explicitly asks (SKILL.md step 6.5); when built, it surfaces the ledger as the headline panel above the milestone status cards.

The two-attempt cap limits automatic implementation churn. Count only failures caused by the produced code.
Do not count environment outages, tool/sandbox failures, or an approved contract revision. After explicit
human/root remediation, a fresh independent PASS may resume dependent milestones without pretending the
automatic agent earned a third attempt; record the remediation and category in the decision log.

Final integration must pass the integration branch's `.ship.json` `gateCommand`, when present, on the final SHA before COMPLETE; record evidence per SKILL.md step 6.5.
Use exact `--scope "release"` without `--gate-config`; a selected milestone config or record cannot
override or satisfy that full normal gate. Preserve design-required rehearsal and separate specific
live-migration authorization before live changes. In an M07-rehearsal/M08-release design, require the
unchanged full root ship gate to exit zero on the final SHA before M08 acceptance, COMPLETE, merge
or deploy. Dependents still require actual PASS of each declared milestone contract.

### Default implementation loop limit

Before fix round 1, run the complete milestone acceptance harness and every named check without
early-stop flags or a hand-picked subset. This is the milestone harness, not the repository-wide
final integration gate. Record its command, candidate SHA, harness revision, enumerated check IDs
(including parameter cases), results and logs. Freeze all those checks, passing and failing, as the
baseline at fix round 1. Where the harness cannot enumerate cases, the coordinator records the test
files/procedures, revision and case inventory in the decision log. The acceptance script runs named
commands; it cannot discover internal cases or enforce a fix-round counter.

Run baseline checks and all later added checks on subsequent acceptance runs. Account by stable
check identity and assertion/procedure, never renamed tests, failure messages or raw count deltas:

- Failures of baseline checks, including regressions of initially passing checks, belong to the
  original bucket. A bundled fix and full named rerun consumes one original fix round when that
  bucket had failures. Added checks never reset that counter.
- Genuinely added assertions or parameter cases belong to the new-check bucket. Record their
  first-seen revision and reason. Their failures do not consume original fix rounds; a mixed fix
  consumes a round in both buckets. Never remove, weaken or relabel a check to recover budget.
  Changed assertions retain the original requirement and add coverage.
- Allow at most two bundled new-check fix rounds total per milestone, not per added check. Stop
  either bucket early when its same failing check set remains on two consecutive post-fix runs.
  Recurring baseline regressions remain in the original bucket. At either cap, leave acceptance
  BLOCKED and obtain a parent ruling for one named narrow fix and return condition. All added
  checks still must pass before clean acceptance.

This coordinator accounting does not bypass the separately enforced worker attempt cap. Extra
dispatches past attempt 2 still require recorded approval and the next -Attempt. Never reset attempt
numbers or create a new chunk identity to evade that gate.

- Build only what the milestone's acceptance checks require. Put everything else in `deferred-findings.md`.
- Fix a review finding only if it has a realistic path in ordinary system use or breaks an acceptance check.
  Record contrived edge cases requiring debugger hooks, deliberately damaged environments, or inputs nobody
  sends as one-line named limitations. Keep the reviewer's verdict on record unchanged.
- Allow at most two build attempts per milestone plus one narrow fresh review of the last change. If real-use
  defects remain, stop and return to the parent or Danny with the exact findings and a recommendation.
  Never open attempt 3 automatically.
- Require a parent ruling to authorize one more narrow change inside the same attempt. Record the exact
  change and its return condition; never reset the cap for other milestones.
- Name tests for behavior, never for an attempt number.
- Waive no gate, independent review, or live check under these rules.

## What this gate does not prevent

- A roadmap whose verification checks are themselves too lax (the gate enforces what the roadmap says, not what a thorough roadmap would say). The dt-roadmap skill owns acceptance-check quality.
- A test file that exists but tests the wrong thing (the gate enforces presence + green exit, not semantic coverage). Adversarial review (dt-review) before dt-build, and human read of the ledger, catch this.
- A milestone genuinely outside the build scope flagged as missing because the roadmap didn't say so (the gate is contract-bound; if the roadmap didn't name an artifact, the gate doesn't ask for it).

The contract is: **whatever the roadmap explicitly names, the build must explicitly produce and verify.**

## Final ledger

Moved from `SKILL.md` step 6.5 (2026-11-23); unchanged rules for `build-acceptance-ledger.ps1`:

- Omit `-RunTests`: normal finalization renders persisted `acceptance-rows.jsonl` without rerunning lifecycle-sensitive
  milestone tests. Explicitly requested revalidation uses `-RunTests`, emitting `build-acceptance-revalidation.{md,html}`
  without overwriting original acceptance.
- Emits `build-acceptance-ledger.{md,html}`, the build's final answer.
- Appends existing `<run-folder>/deferred-findings.md` to both outputs as informational "Deferred / Next Version":
  what the orchestrator deferred and why. No blocker or Danny review. Its `## Known issues` entries are counted in
  the ledger summary as the release's known issues (`review-fix-loop.md` section 7).

