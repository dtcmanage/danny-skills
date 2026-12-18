# dt-build — CHANGELOG

## 2.77.3

- Bound multipart bootstrap output by UTF-8 bytes and retain verified snapshots for complete recovery replay.

## 2.77.2

- Anchor the shared watcher quota script to the resolved repository root; finalize watcher quota policy fixes.

## 2.77.1

- Evaluate watcher quota through the shared dispatch guard; retain refusal blocks and cover host grants with isolated regressions.
- Revalidate persisted quota deferrals against current vendor policy before honoring their saved deadline, including grants created after deferral.

## 2.77.0

- AI-72: read-coordinator-state prints a compact display by default (run identity, one-line jobs/events, grouped unresolved candidates; every authority block byte-identical; complete full output, record, live JSON and diagnostics written to private files; -Full restores the old text). read-coordinator-rulebook prints each section once per session (CLAUDE_CODE_SESSION_ID or CODEX_THREAD_ID, transcript-proven; full again after compaction, on change, or with -Full).
- SKILL.md word headroom: the guard-override procedure moved verbatim to references/model-router/README.md § Guard override; SKILL.md keeps a pointer with the rule that it runs only on Danny's explicit approval. Compatibility note shortened.

## 2.76.11

- Shared model router: guard-override.ps1 lifts the usage guard to 100% host-wide for every session on Danny's approval, until the weekly reset.

## 2.76.10

- Shared model-router drift check now compares like for like across outcome sources (plugin 1.4.62).

## 2.76.9

- AI-179: workers never interrupt gates, tests or builds (new worker rule); dispatch scans worker logs for Ctrl-C/kill (WORKER_SENT_INTERRUPT) and accepts a declared gate run (-GateLog) only from run-gate.sh exit file and the gate own GREEN/summary markers.

## 2.76.8

- Bound open-stage authority bootstrap at 128000 characters while retaining complete mandatory reads and all authority verification.

## 2.76.7

- Publish fixture PIDs atomically, validate fixture ancestry, and guard test cleanup from killing its own process tree.

## 2.76.6

- Bench leaderboard known issues fixed: gauntlet prices, outcome-to-ranking adapter, content task versions and scoreable filter, cli_version in per-calls, GenEval mapping removed, community_scores requires --output, mine_tasks name redaction, deterministic judge retry test.

## 2.76.5

- Keep Linux CLI dispatch finalization in a detached host after caller death; preserve explicit signal stops.

## 2.76.4

- Model router: per-category roster defaults and bench leaderboard page (M08)

## 2.76.3

- Skip approve/hold operator fixtures (approval wait, approval rollover, job stalls) when run under a dt-job caller, matching the existing shard 2/5 skip; DT_JOB_OPERATOR_ONLY protection unchanged.

## 2.76.2

- Guard missing check status when rendering acceptance ledgers under StrictMode; add blocked-output regression.

## 2.76.1

- vendor-limits.ps1 gains -Weekly and observed_at_utc (bench spare-allowance gate)

## 2.76.0

- Add dt-job park: an eligible unmanaged native Command Center session registers a wait, ends its turn, and gets one session-authored completion, stall or failure message through a detached non-model notifier; wait guards eligible callers toward park and fails open; both host adapters direct native unmanaged waiters to park. Successful host transport is recognized while uncertain queued receipts and handoff states stay unknown; silent notifiers stay active through bounded log-folder renewals; the three-shard park suite is registered and validated in the ship gate.

## 2.75.2

- Fix shared Claude shipped-model discovery for adjacent IDs, version its parser cache, and use Haiku 5.5 for the fast Claude backup and mechanical escalation rung (AI-32).

## 2.75.1

- Model router skips a Claude pick the installed Claude CLI no longer ships (stale claude-haiku-4-5-20251001 broke the Command Center launch classifier).

## 2.75.0

- record-gate passes gate scope by file (DT_BUILD_GATE_SCOPE_FILE, SHA-256 recorded); inline DT_BUILD_GATE_SCOPE_JSON only under 64 KiB, fixing Linux Errno 7 on large scopes (File Sorter AI-22). Acceptance command timeout maximum raised from 60 min to 4 h.

## 2.74.5

- Keep unknown router quality outcomes out of drift and reporting failure denominators.

## 2.74.4

- Correct fractional heartbeat window accounting; track owned detached Linux worker CPU and job-private routed output without masking idle work.

## 2.74.3

- Router: Codex weekly guard is now per category (mechanical/extraction 99%, code-review 98%, all else 95%) so cheap work stays off Claude when Codex is near its limit.

## 2.74.2

- Classify close-out ledger milestones from the acceptance row's status and accepted fields instead of keyword-matching the tests notes, so accepted rows that disclose earlier failed rounds no longer render BLOCKED.

## 2.74.1

- Count queued approvals applied after the coordinator exits (logged as continuation_requested "approved <op>") as consumed for closed-approval archival, so they no longer pin the authority bootstrap budget.

## 2.74.0

- Allow guarded carry/drop/consolidate decisions for stacked approval rollovers; add atomic worker decisions, acceptance-row evidence and pruning-only stacks while preserving independent stale/covers review and protected holds.

## 2.73.1

- Allow explicit carry-only archival of decided, consumed approvals from open milestones; preserve every prior rolled clause across stacked recovery; clarify preview output placement and high-effort review.

## 2.73.0

- Add verified closed-approval authority roll-forward with immutable receipts, live-clause carry, archive-aware lifecycle controls, and combined bootstrap preview without a STOP boundary.

## 2.72.2

- dt-job: start the Linux runner under setsid so a caller that kills its process group on exit (a Codex unified-exec command) no longer kills the job (CT202 2026-12-06, j-0001).

## 2.72.1

- Keep milestone gate guidance within the unchanged skill word budget and finalize the reviewed release contract

## 2.72.0

- Add explicitly selected committed milestone gate configurations with scope and config identity while preserving final release binding

## 2.71.16

- Model router outcome sync now appends one row under the lock (30 s wait); update-outcomes merges append-only snapshots and ledger readers keep the last row per key.

## 2.71.15

- Model router: repair proposal Command Center lanes and permanent-ID closure, alert once per failed proposal, and verify real CLI arguments and tier tie semantics.

## 2.71.14

- Model router: repair bench answer normalization and task-bank grading contracts.

## 2.71.13

- Freeze the model-router task bank during golden review; refuse changed paths before review writes or benchmarking.

## 2.71.12

- Detach Linux dispatch worker streams from the caller terminal; promptly stamp HUP, INT and TERM while preserving terminal intentional stops and ordinary-failure retry.

## 2.71.11

- Model router bench accepts only matching effort reassertions and explains unknown gates by cause.

## 2.71.10

- Treat model router signal stops as terminal without retry or fallback; correct shared dispatch ownership.

## 2.71.9

- Model router bench discards abandoned stream attempts while preserving spend and forbidding tool calls.

## 2.71.8

- Workers launched through the shared worker-session helper run in their own process session on Linux, so a launcher group SIGTERM cannot orphan them; dispatch.ps1 traps SIGTERM, still collects the worker report and stamps provenance execution_result=terminated with signal and time.

## 2.71.7

- Isolate implementation, read and managed worker environments from parent Command Center identity; require report-only prompts and verify mocked child launches.

## 2.71.6

- Keep standalone acceptance command logs in cache scratch instead of inherited workstation audit folders; preserve runtime log overrides.

## 2.71.5

- Exclude first-response bootstrap input from bounded reads, allow 750k subsequent input, and preserve actionable partial extracts with vendor regression coverage.

## 2.71.4

- Keep verifier diagnostics outside ledger JSON, block PASS with unknown dispatch provenance, and cover baseline rendering and dispatch gate selection.

## 2.71.3

- Honor category-specific coder and reviewer routing, effective backups and effort-aware proposals through the shared model router.

## 2.71.2

- Record evidenced per-check main baselines; repair explicit authority discovery, command parsing, operator fixtures, progress heartbeat and toolbox jobs; keep source copies and scratch outside synced plans.

## 2.71.1

- Quote installed router read-guard fixture paths so the smoke test works with spaced temp roots.

## 2.71.0

- Require capability/path/hash-checked canonical operator controls; reject unsupported arguments, preserve decision/reason/actor history, withdraw declined queued approvals, and isolate orchestration fixtures from live directors.

## 2.70.0

- Acceptance rows get a write-time schema (append-acceptance-row.ps1, with -Audit). The ledger renders legacy rows lacking status as RECORD_INCOMPLETE with their original gate evidence named, never PASS and never a router rejection; it no longer stamps independent_acceptance=false into builder provenance for them. Router outcomes ignore legacy keyed rows instead of counting them as rejections; rows sharing one dispatch_id stay one outcome.

## 2.69.0

- Add explicit bounded read/extract dispatches: soft size targets, tool/turn/input budgets, preserved partial artifacts and output-only edit finalization.

## 2.68.3

- Fix model router bench lock IO classification and safely reclaim proven orphan runtime nonce files.

## 2.68.2

- Scale runtime tests to host load, serialize sessions safely, attribute reader writes and move detail into references.

## 2.68.1

- Freeze acceptance baselines and isolate later checks; normalize report layouts while rejecting ambiguous contracts; detach job streams, supply log directories, and refresh authority after owned writes.

## 2.68.0

- record-gate.py honours the .ship.json "scratch" key (ram-scratch helper) and records gate.scratch; absent key keeps disk.

## 2.67.4

- Run each milestone gateCommand verbatim through the tracked gate producer before acceptance, including resume and auto-generation.

## 2.67.3

- Block live cutover attempts until a current end-to-end rehearsal milestone has passed.

## 2.67.2

- Stamp missing worker attempt headers in both wrappers, normalize matching formatting, and reject mismatched retries before transport; add shared helper and regression coverage.

## 2.67.1

- Keep overlong awaiting-message path candidates unresolved without weakening required authority validation; add regression coverage.

## 2.67.0

- Add trusted-local gate evidence production and verified scope resolution; preserve exact PowerShell ship semantics, permit isolated nested fixture apps, reject same-app cycles, and keep conservative final checks.

## 2.66.1

- Require an explicit task category in dispatch-guard retry guidance instead of hard-coding routine-coding.

## 2.66.0

- Install a fresh build worktree's packages from its lockfiles (npm ci, pnpm/yarn frozen install, uv sync --frozen) before every substantive chunk dispatch; failures stop as DEPS_INSTALL_FAIL (environment, no attempt used).

## 2.65.2

- Deduplicate model router vendor errors for one rolling hour and clear recovered probe alerts on a successful real preflight.

## 2.65.1

- Fix authority discovery of checkpoint template shape names and host-qualified planning evidence while preserving missing local original checks.

## 2.65.0

- model router: "fable" and "astra" mean the newest release the router has seen (a ladder frontier rung with track_latest; pin by setting it false); ladder lists Fable 5.2 and GPT-6.2 Astra; Codex read-only check no longer crashes outside a git tree

## 2.64.0

- Honor a frontier model Danny names: -ByNameRequest with a quoted selection reason runs it once and records the quote (model-routing rule 4). Fix the Codex read-only check on Linux (stale exit code, output-folder guard, unreadable/locked file codes).

## 2.63.1

- Keep contextual citations out of legacy authority discovery while continuing to verify governing originals.

## 2.63.0

- Model router: retain durable quota-window observations and conservatively classified reset history.

## 2.62.3

- Model router bench: accept Codex 0.171's account/updated reason field and GPT-6.2 Sol's declared send_message_to_user_async tool (calls still rejected).

## 2.62.2

- Shared script update: model router reads Claude usage from inference rate-limit headers when the token lacks profile scope, plus an hourly refresh timer.

## 2.62.1

- Preserve stall episodes through periodic chatter and brief CPU/file bursts; retain real counters, normalize volatile IDs, safely sample noisy UTF-8 output, bound line history, and credit jittered test output, with two-hour fixtures and buffered live capture.

## 2.62.0

- Persist stall episodes, interrupt waits with activity facts, accept expiring stall acknowledgements, and independently escalate overdue jobs through the director with deduplicated fallback; stabilize check-in and resume-contract fixtures.

## 2.61.5

- Codex hook trust: pick a Python with tomllib (skips the Windows Store stub and pre-3.11 interpreters with a clear error) and keep config.toml permissions across the atomic replace.

## 2.61.4

- Prevent duplicate Codex hook trust tables across TOML quoting styles; collapse existing duplicates and validate before atomic replacement.

## 2.61.3

- Restore bounded ship-gate time with independent fixture shards, single-run bootstrap checks and fresh runspaces for pure test calls.

## 2.61.2

- Repair long-run state digests: preserve complete coordinator authority, reverify multipart ownership and discovery, and retain bounded history.

## 2.61.1

- Keep context-guard permission fixtures nonblocking regardless of parent director; profile assertion timings and replace approval fixture sleeps with observed lease renewal and a backdated caller budget. Tolerate loaded hosts with condition-driven fixture waits, durable expired-budget observations, atomic result publication, safely exhausted timestamp budgets, and unique coordinator identities for parallel fixtures.

## 2.61.0

- Add bounded bootstrap entry sections and a verified compact coordinator state digest; defer implementation and canonical policies until their actions, preserve full mandatory authority, and enforce a 20k read-plan budget.

## 2.60.0

- Keep a coordinator alive through a bounded director approval wait with lease renewal, immediate guarded approvals, decline and hold wakeups, and unchanged timeout relaunch recovery. Verify coordinator liveness throughout the wait, count startup and lock time in the caller budget, and retain overridden declines in approval receipts.

## 2.59.0

- Route all build stops to the launching director; retake only from the same provider session, exclude coordinator and job callers while preserving operator refusal wording, reject unresolved delegates, and distinguish director watches from coordinator calls.

## 2.58.1

- Recognize explicit brace and full-date placeholders, expose waiver rules, protect manual regression shards, and expire failed fixtures after seven days.

## 2.58.0

- Start Claude workers with generated live rules and skills disabled; add managed digest preference and a single-entry coordinator bootstrap with a 24k added-token read-plan budget.
- Protect headless PowerShell children and the ship gate from concurrent .NET startup-profile crashes; retain failed assertion output and fixture artifacts.
- Keep missing originals required when path IDs contain date-token letters; recognize explicit templates without stripping single braces or ignoring digest filename suffixes.

## 2.57.0

- Acceptance gates find stale references to moved or deleted paths across languages (whole-token, history and design docs excluded, milestone base), failed gates keep full output in logs with the failing command, and worker briefs loop on their own verification, take network/SSH needs from the gate commands and read live git facts.

## 2.56.0

- Refresh checkpoint status on lifecycle events without failing ledger appends or checkpoint writes, release writer reservations on completion with status/wait/reconcile queue retries and dead-holder diagnostics, preserve completion events on release errors, bound reservation guard waits to 250 ms and verify concurrent status launches exactly once, track Linux descendant CPU and writer worktree activity, and support ledger-recorded rebased branch CAS with resolved old tips, verified patch sets and failure evidence.

## 2.55.1

- Speed up the job and context suites with isolated interpreters and bounded job shards; isolate early generator fixture state.
- Capture child process identity before ledger contention, safely record unavailable identity after exit, and preserve the real child result; regress fast exit under a held ledger lock.

## 2.55.0

- Lean Claude coordinator start: CLAUDE.md loading off, build coordinator instructions regenerated from the live CLAUDE.md chain at every launch (build-orchestrator-rules.ps1; no drift), skills off, tools from the run's coordinator-tools.txt; measured 60.5k -> 21.5k startup tokens, hooks unchanged; DT_BUILD_FULL_CONTEXT=1 opts out.

## 2.54.1

- Resolve test Python from the host standard venv or explicit override, with automatic additive uv provisioning and inherited child PATH.

## 2.54.0

- Orchestration on the Linux host: launch watch (await-coordinator-start, watch-run-state), lane health only by -Preflight, launching session runs resume/approve, watcher relaunches any context-rotation continuation with a starting lease state and finds re-parented survivors by DT_BUILD_COORDINATOR_ID, live-bug fast lane, required plain status_line, gate scope base defined.

## 2.53.1

- Linux script fixes: authority digest skips the live checkpoint and parses spaced paths; worktree ledger from git; case-sensitive read guard on Linux; clean preflight JSON; assemble-codex-prompt comma lists and default preamble; no double-nested run folder; intake warns on missing gate tools; builder logs in the run folder; quiet watcher journal; runnable recognizer accepts python3/bash/sh/uv/make; orchestration test can no longer write the live settings.json.

## 2.53.0

- Release-time severity triage: findings from the final combined review and the final milestone's acceptance block only when critical (broken core flow, data loss, security, broken deploy/rollback); the rest ship unchanged as Known issues in deferred-findings.md via scripts/release-triage.ps1, counted in the acceptance ledger summary, with no fix round or gate rerun. SKILL.md back under its 4490-word cap: usage telemetry, final-ledger options and the build-run-review panels moved to references (usage-telemetry.md, acceptance-contract.md, run-artifact-lifecycle.md), rules unchanged; test-host-adapters checks the Linux hooks adoption target.

## 2.52.6

- Linux parity: dt-job starts the runner with its own output files (an inherited stdout pipe deadlocked callers that capture 'dt-job start' output) and without unnamed secret-looking variables (Windows contract); a zombie PID counts as gone; the usage sweep runs on the Linux session host (Mac still skipped). Tests run on Linux: cmd/ping stand-ins, one-byte exit codes, symlinks, -WindowStyle only on Windows, 100 ms start-time tolerance.

## 2.52.5

- Model router owner jobs now run on the Linux session host (CT202); SNOWWHITE and the Mac are roster observers.

## 2.52.4

- Linux watcher unit gives headless claude -p coordinators CLAUDE_CONFIG_DIR and the long-lived CLAUDE_CODE_OAUTH_TOKEN (EnvironmentFile on Command Center v2's secrets.env); managed Claude runs on CT202 died at launch with an expired OAuth session (run mst-20261122). Claude chunks restore the token on the claude child via shared scripts/claude-headless-auth.ps1, because Claude Code strips it from tool shells and dt-job jobs started by a coordinator never had it; never logged or written to spec.json.

## 2.52.3

- Codex builders and the managed coordinator run with full access on Linux too, as on Windows: POSIX workspace-write keeps every .git folder read-only (even one passed with --add-dir), so sandboxed builders could not stage or commit, and it blocked package indexes such as PyPI. Read-only reviewers and preflight keep the read-only sandbox.

## 2.52.2

- Run on the Linux session host: dt-job runners start from paths with spaces (quoted Start-Process arguments off Windows; jobs never ran from the main checkout before); process identity allows Linux's sub-millisecond start-time jitter (100 ms) so live jobs and coordinators are not judged dead; portable dt-build state dir (LOCALAPPDATA, XDG_STATE_HOME or ~/.local/state), CODEX_HOME falls back to HOME, watcher process walk and managed-coordinator launch without CIM on Linux, systemd user timer registration, python3 fallback for exclusive pytest; Linux paths in docs; file paths reported in backticks.

## 2.52.1

- Review fix loop: the final full gate runs every suite the change touches, chosen by changed paths, matching build-process.md; a failed gate reruns failed tests before the next full pass.

## 2.52.0

- Review and fix loop: findings carry type (app-bug, test-env, docs, design-gap) and severity; one bundled fix per review round; fix rounds run targeted and touched-module tests with a verifier that reads only the fix diff; the complete gate runs once on the final candidate before deploy or merge; host-dependent milestones run a real-host smoke (Command Center item 426).

## 2.51.0

- Managed resume plans boundary/approval reads with boundary-ledger.ps1 and rereads only sources that are new or changed (FS-49 part 2); regression suite no longer reads the live vendor status page and its settings timeout fixture allows 10 s.

## 2.50.7

- Context guard finds the caller's own transcript by session id (CLAUDE_CODE_SESSION_ID / CODEX_THREAD_ID) before falling back to working-directory discovery, so a coordinator run from a repo no longer measures its parent session.

## 2.50.6

- Model router files pending proposals to Command Center and closes them on decision (shared router change).

## 2.50.5

- Chunk cleanup resolves -WorktreePath through git rev-parse so a relative or alias path still matches its worktree; a subdirectory is still refused.

## 2.50.4

- Shared model-router research: routing categories without public benchmarks are skipped instead of stopping new-model research, and a stopped research run alerts Danny with its error.

## 2.50.3

- collect-usage.py: count the renamed Design Studio workstation (and old 3D Design sessions) under its current name; recognise Command Center, Tech HQ and E-Sign.

## 2.50.2

- Require the full repo ship gate on the final integration SHA before reporting COMPLETE.

## 2.50.1

- Make the two-attempt implementation loop limit the default, constrain review fixes to ordinary use and acceptance checks, and require explicit stop rulings.

## 2.50.0

- Model router repair: route Claude and Codex delegation through dispatch.ps1 with per-output evidence, remove the native Agent branch, keep date-shaped Claude results as literal strings, preserve job exit codes in dt-job-runner, and count routed, denied and native delegation in the usage collector.

## 2.49.13

- Model router: add the classification-escalation category (deep thinker) so File Sorter's second-tier classification pass resolves a model; roster validator, roster builder, default roster, docs and tests updated.

## 2.49.12

- invoke-codex-chunk.ps1 retries after capacity/offline/unexplained failures now prepend a CONTINUATION preamble (attempt number, prior duration and failure, stream log) so the worker continues its own prior work instead of asking for takeover; an exit-0 dispatch whose final paragraph asks for confirmation fails as needs_input (CODEX_NEEDS_INPUT, non-zero, never retried).

## 2.49.11

- test-dt-job: keep the suite's temp registry after the pin tests, so delegate fixtures never register in the real run registry (they had raised a real irreversible-fixture alert).

## 2.49.10

- hardware-parallelism: run full gates as their own dt-job, never as a child of a model worker that can drop out.

## 2.49.9

- hardware-parallelism: correct the File Sorter example (the restart was the backup's planned stop; the load proof doubled its downtime).

## 2.49.8

- hardware-parallelism: never run CPU-saturating load proofs on a host serving a live production app; use a VM/fleet host or a CPU cap.

## 2.49.7

- Iterate long end-to-end fix rounds on failed groups plus groups touching changed code; one complete pass on the final candidate decides (FS-134).

## 2.49.6

- FS-133: warn before host-disruptive approval stops about other registered builds running jobs, persist host_conflicts in awaiting status, and require cross-run checks in both host adapters.

## 2.49.5

- Fix FS-132: authority digest stops absolute-path candidates at another file's extension and treats bare artifact names in milestone briefs as non-authority.

## 2.49.4

- FS-131: Count shell reads only when the file is in the reader command segment, preventing script arguments from tripping repeat-read and context-wall guards.

## 2.49.3

- Correct FS-130: project a capped group's finish from recorded durations or its last run, never from completed-test counts; drop the miscalculated 9-hour example.

## 2.49.2

- Size the process-launch cap: pick launcher files by measured subprocess starts, start at half the worker count, and report projected finish when the capped group runs over 3x (FS-130).

## 2.49.1

- Fix FS-129: reject nested PowerShell command strings that expand variables in the outer runner; retain native exit codes and document safe command forms.

## 2.49.0

- Gate design coverage at intake, fixture clients from saved samples, run live API contract checks and surface owned go-live checklists (FS-122, FS-126).

## 2.48.15

- Fix FS-112 gap: verify-codex-prompt accepts attempts 3+ only with a dt-job-recorded -ApprovalOperation (was hard-capped at 2); SKILL.md step b names the approved-retry arguments (FS-127).

## 2.48.14

- Fix FS-120: expose stop ownership and delivered Danny alerts in status; require delegate sessions to arm persistent decision watches. Also FS-121 (anchor managed-resume policy reads), FS-123 (digest skips missing bare artifact names in design/plan documents only), FS-124 (approve keeps -Reason on the approval record), FS-125 (balance whole test files; dry-run new orderings on a few slow files).

## 2.48.13

- Fix FS-119 with deterministic ancestry-checked accepted-chunk branch and worktree cleanup.

## 2.48.12

- Fix FS-117 anchored commands, FS-118 explicit CAS repository, and FS-65 host-overhead bootstrap measurement.

## 2.48.11

- Fix FS-112/113/114/116: verify approved retries, check worker changed-file reports, use heartbeat watchdogs, and document Windows process-start resource recovery.

## 2.48.10

- Fix FS-110 launch-time delegation for routine stops and FS-111 prose path filtering while retaining fail-closed named originals. The dt-job suite now routes every alert to a fake transport and asserts it (FS-115: a fixture alert reached Danny's real Discord).

## 2.48.9

- Run affected tests and fingerprint checks before each full rerun after a fix round (FS-109).

## 2.48.8

- FS-108 overlap starts only after testing and evidence collection end; never fix while a run tests the candidate.

## 2.48.7

- Start the fix round once a failed verdict and defect list are confirmed; report-only corrections run alongside (FS-108).

## 2.48.6

- Every pass runs end to end past failures; fix all findings in one round and repeat until one pass is fully clean (FS-107).

## 2.48.5

- Gate runs refresh the shard durations file automatically (FS-106).

## 2.48.4

- Balance test shards by work: prefer xdist worksteal or a queue; static shards split by recorded durations (FS-105).

## 2.48.3

- FS-103: sample job process-tree peak memory, expose it in status, and size host RAM slots from recent measured job history.

## 2.48.2

- Keep the FromJob relaunch test off the machine-wide pytest lock.

## 2.48.1

- Fix FS-101/FS-102: guard new temporary dt-job run folders, keep copied-run evidence readable, and relaunch saved jobs with exact path overrides and ancestry.

## 2.48.0

- Throughput and hardware: every long-running step gets an explicit parallel-or-serial decision with a named reason (Danny-directed 2026-10-17).

## 2.47.2

- Subagent and teammate coordinators wait for dt-job in the foreground and never end the turn while jobs run (idle-teammate stall, Oct 17).

## 2.47.1

- dt-job cancel kills and verifies the whole worker process tree; wrapper job object kills on close; test-dt-job alerts isolated from Discord (FS-96, FS-97).

## 2.47.0

- Local, reversible work never stops a managed run; lifecycle records are never byte-pinned; roll-forwards run only past the soft target; published tooling is adopted without a stop (FS-95).

## 2.46.1

- Approval files keep timestamp text on rewrite; approval timestamps compare as instants (FS-95).

## 2.46.0

- dt-job status (run level) reports run_status and the pending awaiting stop; watchers read it instead of event types (FS-94).

## 2.45.3

- Roll-forward reviews stay independent: compose archives earlier reviews outside the rollover folder, the prompt forbids consulting them and demands a JSON-only reply, and verify refuses while one remains.
- Roll-forward install names checkpoint lines that point at stop-folder files a rollover lacks (AUTHORITY_ROLLOVER_CHECKPOINT_POINTERS) instead of a bare AUTHORITY_MISSING.

## 2.45.2

- Roll-forward: {clause: X} supersession evidence also accepts an X later folded into a consolidated clause (the first live roll had 487 such drops).

## 2.45.1

- Chunk wrappers keep custody of the worker process tree: a job object tracks every descendant, the output drain is bounded at 30 s after the CLI exits, and orphans (one held a Codex wrapper 33 minutes at 12.7 GB on Oct 15) are stopped and recorded in provenance.

## 2.45.0

- Authority roll-forward record v2: clause text only with an evidence-only provenance sidecar (the first live roll composed 1.0M chars, mostly repeated absolute source paths); reviewed consolidation of restatements into one clause that keeps every restriction; verify refuses a record over the read ceiling.

## 2.44.0

- Add roll-authority-forward.ps1 (prepare, compose, verify, install): each stop rolls the governing stop records into one verbatim current record, drops stale clauses only with evidence and an independent single-dispatch review, appends drops to the evidence-only authority-history.jsonl, and repoints STOP. Digest discovery treats authority-history.jsonl as evidence only and parses .jsonl paths whole.

## 2.43.0

- Add -SingleDispatch to invoke-codex-chunk.ps1 and invoke-claude-chunk.ps1: capacity, offline and unexplained retries fail closed as single-dispatch-refused, recorded in provenance (single_dispatch, single_dispatch_refused_branch, Claude dispatch_count).

## 2.42.3

- The watcher restores run_status runnable when an approval recorded in approvals.json and the ledger was lost from a rewritten checkpoint; repairs are logged to watcher-repairs.jsonl.

## 2.42.2

- The context wall never blocks instruction and policy files (CLAUDE/AGENTS/MEMORY/CONTEXT.md, 00_Resources policy, skill SKILL.md and references); data files stay walled.

## 2.42.1

- Ad hoc runs keep a worker-written -OutputPath report and file the final chat message as <OutputPath>.final.md (provenance: worker_output_kept, final_message_path).

## 2.42.0

- Add data-only evidence notes (dt-job note -Evidence): stored in evidence-notes.json, shown labeled in status/wait, refused when they carry authorization language, and excluded from the authority digest.

## 2.41.2

- Watcher: a coordinator killed by a host restart is not a capacity refusal; the log fallback only counts a refusal in the last 40 lines.

## 2.41.1

- Blocked-report classifier ignores report headers, the verdict word and CHANGED_FILES paths, and matches whole-word denial phrases on one line; a content BLOCKED is no longer labeled sandbox_tool_denied.

## 2.41.0

- Managed runs: worker authority scope. The authority read contract binds the coordinator; worker briefs carry written restrictions and only the originals the task consumes.

## 2.40.2

- dt-job wait on a single job no longer requires -Any or -All; usage examples pass -TimeoutSec.

## 2.40.1

- Re-release of 2.40.0 with console-wrap-tolerant reason-cap test.

## 2.40.0

- Worker dispatch: -MaxFixRounds with a no-progress stop, -ValidateOnly, effective selection-reason length check (FS-62), ad-hoc output outside the project tree, prompt-sibling resolution, dt-job requeue and documented -DependsOn chaining.

## 2.39.0

- Revision resolver adds append-only proofs for pinned runtime files (protected rows unchanged) and ON_MAIN proofs against any repo via -RepoRoot, incl. the workspace repo.

## 2.38.5

- Model router bench (shared component): bench tests use a fake renderer, and the ranked renderer finds browser-smoke through DANNY_BROWSER_SMOKE_DIR outside the workspace tree; the task bank is unchanged (FS-69).

## 2.38.4

- Read-only Codex reviewers run in the real MXC sandbox (shared process wrapper); a blocked sandbox read is reported as a blocked review, not a pass.

## 2.38.3

- Model router bench (shared component): broken or quota-blocked Codex calls stay out of bench results; recovered dispatch failures no longer break quality ties.

## 2.38.2

- Worker standing rules: run the full named test selection without early-stop flags, classify and fix every failure per round; the two-attempt limit counts rounds, not failing tests (FS-60).

## 2.38.1

- Review-input guidance moved from SKILL.md into references/subagent-prompts.md to keep SKILL.md within its word cap (FS-56 follow-up).

## 2.38.0

- Review-input snapshot packets (prepare/verify-review-packet.ps1, references/review-inputs.md) let reviews pin mutable operator context as a snapshot; shared path identity treats slash spelling, case and trailing separators as one path (FS-56).

## 2.37.1

- Usage collection and the machine test lock use a shared Eastern-time helper that works without the tzdata package; test dependencies are declared in requirements-test.txt and preflighted by the ship gate (FS-66).

## 2.37.0

- New read-only resolve-tooling-revision.ps1 maps a tooling file's exact bytes to the danny-skills main commit that published it, so pinned runs can accept releases automatically and stop only on unpublished edits (FS-68).

## 2.36.1

- Watcher trusts a matching coordinator exit receipt over log text when classifying capacity refusals; a clean exit no longer stops a run as capacity (FS-67).

## 2.36.0

- dt-job approval queue applies and records correctly (FS-57); MODEL_SELECTION prints when the model resolves (FS-59); optional machine test lock that a job or acceptance entry opts into with exclusive_reason, never by default (FS-58)

## 2.35.1

- Codex jobs refused for vendor capacity are classified capacity (not ROUTER_UNEXPLAINED) and retry the same model and effort after 5, 10 and 20 minutes (35-minute bound), with attempts and waits in provenance; outcome mining excludes capacity from model quality.

## 2.35.0

- Managed resume reads a hash-verified authority digest at bootstrap and each governing original in full right before its action (32,000-character target, 96,000 ceiling); discovery handles compressed checkpoints (aliases, glued prose, brace lists, inherited_boundary enumeration). The watcher records context walls for coordinators that never marked bootstrap, the checkpoint installer stays allowed past the wall, and coordinator launches refused for vendor capacity back off 5/10/20 minutes without spending thrash or cap budgets.

## 2.34.2

- Routing-compliance counter counts router wrapper calls (no -Model) as routed, taking category from -Category or -Tier; cache version 4 re-tallies history.

## 2.34.1

- The dt-job test suite holds in-flight jobs on release files instead of Start-Sleep timers, so its queue, dependency, mutation-key, cancel and check-in scenarios no longer race the clock under load (two flakes seen on Oct 12 during concurrent suite runs; three concurrent runs pass after the change).

## 2.34.0

- The PreToolUse hook records each single-file read per coordinator in hook-reads.jsonl and denies the third full read of the same file, pointing to read-evidence slices; sliced reads still pass. The watcher's automatic kill handoff lists the killed coordinator's top repeated reads. Driven by a live coordinator that read one 20 KB boundary file 72 times before bootstrap.

## 2.33.0

- Run-level worker pin: dt-job pin -Vendor codex|claude -Model <id> (operator-only, or -PinVendor/-PinModel on register-run) stores the pin on the registration; dt-job start refuses a worker on the other vendor and passes DT_BUILD_RUN_PIN_VENDOR/MODEL to every job; both chunk wrappers dispatch on the pinned model without -Model and fail closed on a conflicting vendor or model; status, wait and read-resume-record show the pin, so handoffs no longer restate it.

## 2.32.0

- Every launch row records a checkpoint fingerprint (SHA-256 of the Next step section). The watcher stops a run after two consecutive launches that made no progress on an unchanged fingerprint, instead of waiting for six in an hour; the Discord alert names the coordinators and the last five commands of the dying one. Resume re-arms it like the other caps.

## 2.31.0

- read-evidence.ps1 takes -JobId <id> -File summary|stdout|stderr|spec|report|provenance and resolves the file from the job record, so coordinators stop guessing evidence names; a miss inside a job folder lists the files that exist, and a bare run-file name suggests its run-folder path. Status and wait envelopes carry a one-line evidence_hint.

## 2.30.1

- dt-job.ps1 and collect-usage.ps1 resolve the skill folder's link target before walking up to the repo root, so dt-job's Discord alert script and the router scripts are found when dt-build runs through the Codex skill junction; the dt-job suite loads the library through a real junction and checks the fallback.

## 2.30.0

- Job summaries and the status, wait and check-in envelopes carry report_verdict (the worker report's VERDICT), failure_category and wrapper_pass from the wrapper's provenance; a succeeded job whose report says FAIL or BLOCKED, or whose wrapper reported failure, now reads verdict fail with a blocker naming the report. Coordinators no longer open each report to learn the outcome.

## 2.29.0

- The PostToolUse hook records every git worktree add a coordinator runs in worktrees.jsonl. The watcher's automatic kill handoff lists the trees that coordinator created (recorded and live, by admin-directory creation time), and read-resume-record.ps1 returns worktrees (recorded and live since the run's first launch) so a successor reuses the right tree instead of creating a parallel one.

## 2.28.1

- The ship gate runs the host-adapter, context-guard, dt-job and wrapper regression suites before the plugin validate-only build. Get-DtCtxTokens finds newlines with a native reverse search instead of a per-byte PowerShell loop (multi-MB fixture reads drop from about 1.5 s to under 200 ms), so the context-guard timing check no longer flakes under load. The regression suite's hang scenario sends a prompt under the dispatch size guard again, and the guard has its own regression check.

## 2.28.0

- The watcher writes a compact handoff note, built from the job ledger and the coordinator log, for a coordinator it kills at its context limit; a coordinator's own note is never overwritten. read-resume-record.ps1 returns the newest such note as kill_handoff.

## 2.27.2

- Job envelopes decode a pwsh child's CLIXML stderr and strip ANSI colour codes, so a failed job's real error reaches the coordinator instead of being cut off inside one long XML line.

## 2.27.1

- hold no longer waits for a live watcher-launched coordinator to exit: it only adds a reason to Danny's DM. approve, resume and delegate still wait.

## 2.27.0

- Repeat-wall guard: when a coordinator uses up its working room without starting a job, the watcher records the files whose reads filled it (context-wall.json). The next coordinator sees them in its resume record, and the PreToolUse hook denies direct reads of them, sending the read to a mechanical worker.

## 2.26.0

- Added the hold verb: a delegate holding a stop on purpose records why, and the 15-minute escalation DM tells Danny who is holding it and why instead of saying nobody approved it.

## 2.25.2

- model router: read-only Codex workers on Windows can read files (unsandboxed with an unchanged-tree check); the ad-hoc wiring test uses the fixture Claude CLI.

## 2.25.1

- model router: chunk wrappers refuse prompts over 400,000 characters (PROMPT_TOO_LARGE) and point to path-plus-sha256 references.

## 2.25.0

- model router: chunk wrappers gain -AdHoc for one-off work outside a dt-build run (routing and accounting kept, dt-build envelope checks skipped).

## 2.24.0

- Operator notes: dt-job note adds standing instructions in operator-notes.json that run status, every wait and read-resume-record show in full; coordinators follow them and never copy them into the checkpoint.

## 2.23.0

- Approval delegation: dt-job delegate routes routine await-danny stops to a named session with no DM; the watcher DMs Danny after 15 unapproved minutes; production, install, Azure, irreversible and -AlwaysNotify stops always DM; finish sends a digest of delegated approvals.

## 2.22.1

- No job is stopped on time: -TimeoutSec is every job's expected duration and reconcile never ends a live job past it; stalls surface at check-ins.

## 2.22.0

- model router: chunk wrappers have no time limit under dt-job; activity check-ins flag stalls instead.

## 2.21.19

- model router: the bench lets Codex retry its own stream errors and names final errors by code.

## 2.21.18

- Coordinators get 250k tokens of working room past startup: wrap-up at baseline + 250k, handoff-only at + 280k. Managed Codex runs Sol at its 872k window (compaction at 800k) with the hard limit capped at 760k and the watcher backstop at 790k; Claude stays capped at 240k. SKILL.md no longer has drivers pass -TimeoutMs 600000.

## 2.21.17

- Coordinators get 150k tokens of working room past startup: wrap-up at baseline + 150k, handoff-only at + 180k, hard limit capped at 240k and watcher backstop at 252k to stay under Codex Sol's usable window.

## 2.21.16

- Managed Codex coordinators get the context hooks as trusted session flags and hand off at a safe point after the soft limit; past the hard limit only handoff steps run, and the watcher kills only as a backstop (30k tokens past hard or 10 minutes). Doc word limits restored.

## 2.21.15

- Use a lean bridge and source-rendered coordinator rulebook for managed Codex resumes; preserve authorization reads and strip the opt-out from all workers.

## 2.21.14

- Chunk wrappers default to 45 minutes for coder work and 30 for deep-thinker work instead of 10, and dt-job start raises a wrapper job's shorter -TimeoutSec, so builders are no longer killed mid-work.

## 2.21.13

- Exclude ledger-proven productive rotations from the thrash cap, retain a distinct 30-launch ceiling and consumed-cursor evidence, narrow managed resume bootstrap, archive bounded checkpoints, and add progress/baseline regression gates.

## 2.21.12

- Shared model router: ranked judging calls a winner only on a statistically significant lead over 16 rounds; lower-effort and swap proposals are blocked when they trail.

## 2.21.11

- Shared model router: new models read 'researched' after their release research pass instead of staying 'unprofiled'.

## 2.21.10

- Shared model router: bench call time limit is now set per job; deep-thinker calls get 15 minutes so hard questions can finish.

## 2.21.9

- Watcher, chunk wrappers and shared router messages state quota as X% used / Y% left with reset times in US Eastern, so a remaining-percent reading is never mistaken for usage.

## 2.21.8

- Shared model router: Codex prompts rejected as too large (input_too_large) now fail fast as a tooling failure, with no retry and an alert naming the prompt size and the limit.

## 2.21.7

- Model router bench runs model calls side by side (default 32 at once) and asks both judges at the same time; a deep-thinker comparison drops from hours to minutes.

## 2.21.6

- Model router usage reads as X% used / Y% left in the weekly report, limits CLI, and limit wait reasons; the weekly report adds a Codex usage line.

## 2.21.5

- A rotating coordinator no longer consumes its own continuation request, so the watcher always relaunches a successor; rotation steps now consume handled events first.

## 2.21.4

- Model router re-checks Codex limits live when a stale reading says Codex is blocked, so a usage reset is seen without waiting for a Codex run.

## 2.21.3

- Live test harness checks the real model router first and skips any vendor the router says to wait on, so live tests never run past the usage guard.

## 2.21.2

- Shared model router: DT_ROUTER_GUARD_OVERRIDE lifts the 95% quota guard for named vendors in one process, only on Danny explicit permission.

## 2.21.1

- Final-integration fixes: safe hook install on a settings file with no hooks key, managed start reachable from an interactive session, watcher triggers only on actionable events, hook binding independent of bootstrap order, live harness fixes for Codex 0.162 rollouts.

## 2.21.0

- Orchestration hardening: job ledger and bounded evidence, watcher and managed relaunch, context guard and hooks, report v3 and continuation, host adapters, scenario validation and adoption procedure.

## 2.20.6

- Shared model router scripts: declined effort swaps stay declined, one bench comparison at a time, research replies parse past a timestamp preface.

## 2.20.5

- Model router bench: each Codex bench call saves the app-server weekly rate-limit snapshot as a fresh reading (ephemeral turns write no rollout file, so the spend stop had no Codex baseline and hit the call cap); the runaway call cap rises to 700, above a two-tier deep-thinker job. A rep whose first two attempts were vendor identity failures gets a third attempt.

## 2.20.4

- Model router bench: per-call and per-tier timing, call counts and latency in telemetry, a bench ledger (state/bench/ledger.jsonl) recording cost, duration and quota per comparison; an undecided quality verdict no longer qualifies effort-down or swap proposals. Codex judge turns that send rendered images now pass the raw-evidence check (input_image), so Astra image judging works live. A spend baseline must be a reading observed within 10 minutes of the comparison start, so earlier jobs' use no longer halts a later comparison. A vendor-incident block now needs a status-page outage; degraded_performance is recorded but never blocks.

## 2.20.3

- Model router: new-model bench comparisons run in the overnight cadence with the release research pass (one per job the model does not already hold), never from the daytime catalog check.

## 2.20.2

- Model router: a triggered bench comparison with the same job, models, effort, bank and judges is run once (duplicates are logged, not re-run), and the nightly cadence no longer queues refresh research on its own; research runs only for a new frontier-vendor release or on Danny's call (run-router-cadence.ps1 -Refresh).

## 2.20.1

- Model router benchmark: private task bank beside the router state, Aider and HLE importers, a Node test grader, ranked quality tasks judged blind by both judges, quality verdicts that gate swap, effort and tie proposals and are rechecked at approval, a per-comparison spend stop, and valid UTF-8 bench output. The in-repo bank is now 25 tasks, so answer sheets need fresh approval.

## 2.20.0

- Add difficulty tiers to model routing: chunks run at standard (medium effort) or hard (high effort) through -Difficulty and -DifficultyReason, a failed standard attempt retries at hard with -RetryAtHardFrom before moving a model up, approved ties go to the vendor with more weekly quota left, and work harder than high effort waits on a frontier request Danny approves by name. The benchmark gains grounding tasks that catch made-up answers.

## 2.19.7

- Isolate model router benchmark calls from personal configuration, accept a single fenced answer with surrounding prose, and report first-attempt failures per model.

## 2.19.6

- Preserve UTF-8 model prompts and responses across redirected process and PowerShell shim boundaries.

## 2.19.5

- Correct model router starter-bank grading, fix judge effort and duration-aware usage pricing, bind proposal approval to current evidence, and retire the obsolete canary runner.

## 2.19.4

- Correct model router grading for typed React notes and malformed ledger entities.

## 2.19.3

- Make benchmark answers tool-free, reject shadow effort proposals, and ignore unrelated duplicate vendor status names.

## 2.19.2

- Use active CLI discovery for benchmarks, disable inherited time reminders, and price cache writes explicitly.

## 2.19.1

- Refresh a rejected automatic Codex catalog from the current CLI; preserve quota and fallback behavior.

## 2.19.0

- Expand shared model routing with triggered internal benchmarking, Mac-local observation and concurrent outcome safety.

## 2.18.1

- Update the shared vendor-failure diagnosis consumer version for degraded-component handling when the incident feed is unavailable.

## 2.18.0

- Add router diagnosis verdicts, vendor-incident failover, research and canary reliability, acknowledge support, and a routing compliance report with execution-aware command counts.

## 2.17.0

- model router consolidation: the routing section points at the shared router (one category per chunk, resolve without -Lane, dispatch on the returned vendor with -Effort, print MODEL_SELECTION, retry once on ROUTER_LIMIT, wait carries resume_after_et); context discipline trimmed to the load-bearing rules; wrappers take -Effort; bridge mode and the v1 table are gone

## 2.16.4

- model router: read Claude weekly usage from the OAuth usage endpoint (5-minute cache, token never stored) and move Claude jobs to their Codex backup at 95%, same as Codex; weekly cost report shows the Claude weekly and 5-hour readings

## 2.16.3

- model router: price GPT-6.1 Sol and Sonnet 5.5 so reports and canary stop showing them unpriced; canary finds claude.exe when claude.ps1 is absent and strips the session timestamp stamp and markdown fences before grading, and the code-review grader judges the whole answer (Claude models were never canaried, and fenced code failed every code task)

## 2.16.2

- Router: GPT-6.1 Sol replaces GPT-6 Sol as the Codex Sol rung; research retries transient Codex failures, keeps Codex error output, and checks Artificial Analysis for launch-day scores.

## 2.16.1

- Model router alerts refuse real delivery from tests.

## 2.16.0

- Roster dispatch: delegated work resolves by category without a lane and routes to the returned vendor; math and analysis categories; wrappers fail closed on router wait; no frontier escalation (model router v2).

## 2.15.2

- Model router: research grades must be confirmed by two runs, the current pick keeps its place without evidence, older models need a higher grade, protected work only moves up, and evidence routing waits for approval.

## 2.15.1

- Model-router research now sends its profile schema inside the prompt, so research runs produce valid profiles.

## 2.15.0

- Route build chunks through the shared model router with bridge defaults and evidence-based picks.

## 2.14.2

- Codex resolver never auto-routes frontier models (catalog description 'frontier', e.g. GPT-6 Astra, Fable-tier cost): complex and standard now resolve to GPT-6 Sol, light to Luna; frontier runs only as an explicit -Model override.

## 2.14.1

- Claude-lane provenance records the exact model version that ran (resolved_model from the CLI's JSON modelUsage, plus models_used and total_cost_usd) instead of the alias; a run outside the requested family or with no model report fails closed.

## 2.14.0

- Codex tier models are auto-selected from the live account catalog (codex debug models): the newest generation ranked by catalog priority maps to complex/standard/light, so new OpenAI releases are picked up with no edit; hardcoded 5.6 slugs removed, -Model is an explicit override that fails closed, provenance records model_ladder, and usage attribution keeps full gpt slugs.

## 2.13.1

- Corrected stale wording: Codex is the most-used orchestrator in practice (usage ledger); only its stage-2 hardening remains unbuilt.

## 2.13.0

- Automatic usage telemetry: collect-usage.ps1/.py sweep Claude Code and Codex session logs at intake and completion into a per-machine usage ledger and usage-dashboard.html, with one-time advisory alerts for bloated context, nested agents, resume messages, idle cache loss, and Opus overuse. Also lands the JSON acceptance-artifact fix (extract-named-artifacts and verify-milestone-acceptance recognize .json paths) and the local file-link contract wording.

## 2.12.0

- Context discipline and lane default: standing no-nested-agents, quiet-output, and ~100-tool-call checkpoint rules in every assembled prompt with a CONTINUATION_STATE report field; fresh-session continuation replaces resuming a working builder; thin-orchestrator rules; standard tier is the default and complex must be earned; dispatches stay in the orchestrator's family (codex-host verifies on Codex, claude-host should build on Codex); invoke-claude-chunk.ps1 starts a slim session (no MCP, no Agent tool) with -ReadOnly for verifiers.

## 2.11.2

- Shared canonical-dimension-contract.md: security minimum checks apply only to artifacts with external actors or untrusted input; no change to this skill's own files.

## 2.11.1

- Shared canonical-dimension-contract.md: Resilience security-minimum N/A standard scales to stakes; no change to this skill's own files.

## 2.11.0

- Enforce a mandatory pre-dispatch model-selection report and persist its reason and canonical line in both lane wrappers.

## 2.10.1

- Restore the Codex implementation lane on Windows: invoke-codex-chunk.ps1 runs substantive chunks unsandboxed via explicit default_permissions (Codex removed its Windows sandbox; workspace-write failed closed and blocked every command); provenance records the effective mode.

## 2.10.0

- Model-selection disclosure: every subagent dispatch states the selected model and a one-sentence reason in chat for tier-routing tracking.

## 2.9.1

- Dual-harness wording pass from the Codex harness review: harness contract + CLAUDE_DISPATCH abstraction used in steps 6.b/6.c/6.d/6.5, lane-neutral prompt assembly, Claude-tier preflight on codex-host, compatibility/invocation wording, ScheduleWakeup dropped from allowed-tools, approval posture recorded in Codex wrapper provenance. Codex orchestration remains unverified end-to-end.

## 2.9.0

- Two-lane model tiering: Claude-lane tier map (haiku/sonnet/opus), light-tier implementation allowed with escalate-on-retry, cross-model dispatch via new invoke-claude-chunk.ps1, milestone scope lock with DISCOVERED_ENHANCEMENTS report field (report contract v2), orchestrator-owned enhancement triage, deferred-findings section in the final ledger.

## 2.8.3

- Aligned light-tier Codex fallbacks with the canonical GPT-5.6 matrix while retaining strict cache validation.

## 2.8.2

- Added the pack-wide version-policy gate to danny-skills finalization.

Historical `metadata.changelog` entries, relocated verbatim from the SKILL.md frontmatter on
2026-07-05 so the skill no longer loads ~1,000 words of history on every fire. Newest first; new
entries go at the top. The connective lead-ins ("Prior ...", "Previous ...") are preserved exactly
as they appeared in the original single frontmatter string.

## 2.8.1

- Added deterministic GPT-5.6 routing and invocation provenance: Terra/medium for standard chunks,
  Sol/medium for load-bearing or second attempts, and Luna only for light preflight/routine work.
- Fixed the impossible parent/child Git ref contract by making `build/<RUN_ID>` the sole state carrier.
- Final ledgers now render append-only acceptance rows by default, require commit-backed implementation
  evidence, preserve semantic downgrade approvals, and avoid rerunning disposable-environment tests.
- Acceptance commands no longer duplicate inner pytest calls, use bounded file-redirected execution to
  avoid stdout/stderr deadlocks, and cannot PASS final acceptance without an executed command.
- Fixed fresh-process intake, stale `dev` defaults, junction root resolution, multi-check load-bearing
  detection, and non-blocking drift exits. Added dependency-preflight and attempt-category semantics.
- Hardened the canonical Codex wrapper with an internal process-tree timeout, structured report validation,
  effort/model compatibility checks, failure provenance, and redaction of both streams and retained output.
- Final ledger evidence now resolves the recorded commit in live Git history, rejects compound pseudo-PASS
  statuses and unapproved per-check downgrades, and blocks protected-branch intake/CAS mutations.
- Added a hermetic regression suite covering historical false-PASS cases, noisy/deadlocked commands, model
  fallback, malformed/hanging Codex processes, branch preparation/CAS, resume safety, and the two-attempt cap.

## 2.7.1

- `verify-milestone-acceptance.ps1` spawns named commands via `-EncodedCommand` so embedded double quotes
  (for example, quoted paths) no longer truncate the command.

## 2.7.0

- Added per-milestone `_build-state.md` checkpoints using the dt-pipeline template and COMPLETE marking.
- Made `build-run-review.html` on-request only and accepted `design-final-*.md` intake.
- Relocated frontmatter changelog history to this file.

## 2.6.0

- Roadmap-preferred-not-required intake: dt-build now accepts a finalized design (design-final.md / plan-draft.md) as input, not only a dt-roadmap roadmap.md. New procedure steps 2 (detect roadmap vs design), 2.5 (auto-generate the roadmap from a design via the canonical skills/dt-roadmap/scripts/build-roadmap.ps1 — no re-implemented milestone parsing, no schema duplication), and 2.6 (validate, formerly step 2). A roadmap is preferred for heavier builds (many milestones or any load-bearing/gate milestone, which dt-build now recommends a reviewed dt-roadmap pass for) but is never a hard requirement; when a design lacks an Implementation Sequence / Validation Gates surface the build STOPS with the producer's graceful explanatory message instead of crashing. 'When this fires' and references/shared-input-routing.md updated to document design-or-roadmap intake.

## 2.5.0

- Prior 2.5.0 trunk-based-branch-model: integration target moved off the retired dev branch to a short-lived build/<RUN_ID> branch cut from main (2026-05-28 workspace-wide trunk migration); per-milestone accepted work compare-and-swaps onto build/<RUN_ID>, and the rehearsed branch is left for a separate human-authorized /git-merge-feature to main (dt-build never writes to main). scripts/dev-cas-update.ps1 renamed to scripts/branch-cas-update.ps1 and generalized (mandatory -TargetBranch/-ExpectedTargetSha; output keys target_branch/expected_target_sha/observed_target_sha; CAS_* error prefixes). branch-contract.md, resilience-security.md, and subagent-prompts.md updated.

## 2.4.0

- Prior 2.4.0 behavior retained: Per-milestone acceptance gate now evaluates EVERY verification-manifest row for a milestone, not just the first. Prior implementation (verify-milestone-acceptance.ps1) used `Select-Object -First 1` against the rows matched by milestone-id, so any milestone with multiple CHK-* checks had partial gate coverage — only the first check's procedure was parsed for artifacts/commands and only its named test command was run. Calibration event: 2026-05-27 db-durability build at file-sorter, where M02 reported PASS by running only CHK-M02-POPULATED-UPGRADE while CHK-M02-ROLLBACK and CHK-M02-STALE-V11-REGRESSION were silently skipped despite being load-bearing in the roadmap. v2.4.0 changes: (1) verify-milestone-acceptance.ps1 pools every matching verification row, extracts artifacts and commands per row, presence-checks each row's artifacts against the working tree, runs each row's named commands under -RunTests, and folds every exit code into the verdict. JSON output adds a `verification_checks` array (each element exposes check_id, procedure_text, artifacts_named/present/missing, commands_named, command_results, test_status, blockers) alongside the existing top-level fields (status/accepted/blockers/artifacts_missing/commands_named/command_results) which remain the rolled-up view consumed by build-acceptance-ledger.ps1. status is PASS only when every check's blockers are empty. (2) build-acceptance-ledger.ps1 surfaces the per-check breakdown in the HTML ledger as a Verification Check Detail section — one sub-table per milestone listing each CHK-* id, status badge, named artifacts (with missing markers), and named commands with exit codes. Markdown ledger remains the roll-up. (3) acceptance-contract.md updated to document that the gate evaluates every verification row per milestone — the contract previously read as if every check was enforced; v2.4.0 makes the implementation match.

## 2.3.1

- Previous 2.3.1 acceptance gate fixes (pytest -> python -m pytest, downgrade_approved_by parser + APPROVED_DOWNGRADE status) are retained unchanged.
