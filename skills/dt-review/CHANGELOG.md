# dt-review changelog

- 1.19.24 (2026-12-18): Shared model router: guard-override.ps1 lifts the usage guard to 100% host-wide for every session on Danny's approval, until the weekly reset.

- 1.19.23 (2026-12-18): Shared model-router drift check now compares like for like across outcome sources (plugin 1.4.62).

- 1.19.22 (2026-12-18): AI-179: workers never interrupt gates, tests or builds (new worker rule); dispatch scans worker logs for Ctrl-C/kill (WORKER_SENT_INTERRUPT) and accepts a declared gate run (-GateLog) only from run-gate.sh exit file and the gate own GREEN/summary markers.

- 1.19.21 (2026-12-16): Model router: per-category roster defaults and bench leaderboard page (M08)

- 1.19.20 (2026-12-16): vendor-limits.ps1 gains -Weekly and observed_at_utc (bench spare-allowance gate)

- 1.19.19 (2026-12-13): Preserve Claude router WAIT reason and resume deadlines before model/effort consumption or numbered-state changes; add isolated wait and successful fixed-lane invocation regressions.

- 1.19.18 (2026-12-13): Fix shared Claude shipped-model discovery for adjacent IDs, version its parser cache, and use Haiku 5.5 for the fast Claude backup and mechanical escalation rung (AI-32).

- 1.19.17 (2026-12-13): Model router skips a Claude pick the installed Claude CLI no longer ships (stale claude-haiku-4-5-20251001 broke the Command Center launch classifier).

- 1.19.16 (2026-12-12): Keep unknown router quality outcomes out of drift and reporting failure denominators.

- 1.19.15 (2026-12-08): Router: Codex weekly guard is now per category (mechanical/extraction 99%, code-review 98%, all else 95%) so cheap work stays off Claude when Codex is near its limit.

- 1.19.14 (2026-11-29): Model router outcome sync now appends one row under the lock (30 s wait); update-outcomes merges append-only snapshots and ledger readers keep the last row per key.

- 1.19.13 (2026-11-29): Model router: repair proposal Command Center lanes and permanent-ID closure, alert once per failed proposal, and verify real CLI arguments and tier tie semantics.

- 1.19.12 (2026-11-29): Model router: repair bench answer normalization and task-bank grading contracts.

- 1.19.11 (2026-11-29): Freeze the model-router task bank during golden review; refuse changed paths before review writes or benchmarking.

- 1.19.10 (2026-11-29): Shared bench validates configuration controls and distinguishes split judges from execution failures.

- 1.19.9 (2026-11-29): Model router bench validates the accepted response after a stream retry and retains abandoned usage.

- 1.19.8 (2026-11-29): Workers launched through the shared worker-session helper run in their own process session on Linux, so a launcher group SIGTERM cannot orphan them; dispatch.ps1 traps SIGTERM, still collects the worker report and stamps provenance execution_result=terminated with signal and time.

- 1.19.7 (2026-11-29): Isolate review and preflight child environments and emit report-only reviewer prompts while preserving transport bytes.

- 1.19.6 (2026-11-28): Honor category-specific review and planning model choices and their effective other-vendor backups through the shared router.

- 1.19.5 (2026-11-28): Shared model router outcomes: legacy acceptance rows without status no longer count as rejections; rows sharing one dispatch_id stay one outcome.

- 1.19.4 (2026-11-27): Fix model router bench lock IO classification.

- 1.19.3 (2026-11-27): Tolerate loaded-host fixture startup and report shared router disk-full failures accurately.

- 1.19.2 (2026-11-27): Deduplicate model router vendor errors for one rolling hour and clear recovered probe alerts on a successful real preflight.

- 1.19.1 (2026-11-26): model router: "fable" and "astra" resolve to the newest release the router has seen (ladders.json track_latest); ladder lists Fable 5.2 and GPT-6.2 Astra

- 1.19.0 (2026-11-25): Model router: retain durable quota-window observations and conservatively classified reset history.

- 1.18.10 (2026-11-25): Model router bench: accept Codex 0.171's account/updated reason field and GPT-6.2 Sol's declared send_message_to_user_async tool (calls still rejected).

- 1.18.9 (2026-11-25): Shared script update: model router reads Claude usage from inference rate-limit headers when the token lacks profile scope, plus an hourly refresh timer.

- 1.18.8 (2026-11-23): Shared script update: runnable-command recognizer accepts python3/bash/sh/uv/make (dt-roadmap); claude headless auth comment wording (dt-review).

- 1.18.7 (2026-11-23): Linux session-host fixes (2026-11-23): see plugin 1.1.3.

- 1.18.6 (2026-11-23): Model router owner jobs now run on the Linux session host (CT202); SNOWWHITE and the Mac are roster observers.

- 1.18.5 (2026-11-23): Claude rounds restore the long-lived CLAUDE_CODE_OAUTH_TOKEN on the claude child (shared scripts/claude-headless-auth.ps1): Claude Code strips it from tool shells, so rounds launched from a session fell back to an expired login.

- 1.18.4 (2026-11-22): Codex lane finds the plain Linux codex binary; temp dirs from GetTempPath so Claude and Codex rounds run without TEMP; bash single-line script calls; backticked absolute paths.

- 1.18.3 (2026-11-15): Model router files pending proposals to Command Center and closes them on decision (shared router change).

- 1.18.2 (2026-11-15): Shared model router update: writer roster accepts the approved xhigh effort; bench bank scan skips installed harness dependencies.

- 1.18.1 (2026-11-15): Shared model-router research: routing categories without public benchmarks are skipped instead of stopping new-model research, and a stopped research run alerts Danny with its error.

- 1.18.0 (2026-11-06): Model router repair: run review rounds through the repaired wrappers and dispatch.ps1, remove native-subagent guidance, and return byte-exact Claude round output.

- 1.17.3 (2026-11-04): Model router: add the classification-escalation category (deep thinker) so File Sorter's second-tier classification pass resolves a model; roster validator, roster builder, default roster, docs and tests updated.

- 1.17.2 (2026-10-19): Require durable API sample citations at intake and retain samples outside review scratch (FS-126).

- 1.17.1 (2026-10-18): Anchor runnable script paths to resolved skill and repository roots (FS-117).

- 1.17.0 (2026-10-17): Throughput and hardware: every long-running step gets an explicit parallel-or-serial decision with a named reason (Danny-directed 2026-10-17).

- 1.16.34 (2026-10-14): Shared process wrapper: blocked-report classifier ignores report headers and paths (dt-build 2.41.1).

- 1.16.33 (2026-10-13): Model router bench (shared component): bench tests use a fake renderer, and the ranked renderer finds browser-smoke through DANNY_BROWSER_SMOKE_DIR outside the workspace tree; the task bank is unchanged (FS-69).

- 1.16.32 (2026-10-13): Read-only Codex reviewers run in the real MXC sandbox (shared process wrapper); a blocked sandbox read is reported as a blocked review, not a pass.

- 1.16.31 (2026-10-13): Model router bench (shared component): broken or quota-blocked Codex calls stay out of bench results; recovered dispatch failures no longer break quality ties.

- 1.16.30 (2026-10-13): Shared process wrapper classifies Codex capacity refusals as capacity, and model router outcome recording treats them as vendor availability, not model quality.

- 1.16.29 (2026-10-11): model router: read-only Codex workers on Windows can read files (unsandboxed with an unchanged-tree check); the ad-hoc wiring test uses the fixture Claude CLI.

- 1.16.28 (2026-10-11): model router: chunk wrappers refuse prompts over 400,000 characters (PROMPT_TOO_LARGE) and point to path-plus-sha256 references.

- 1.16.27 (2026-10-11): model router: chunk wrappers gain -AdHoc for one-off work outside a dt-build run (routing and accounting kept, dt-build envelope checks skipped).

- 1.16.26 (2026-10-11): model router: chunk wrappers have no time limit under dt-job; activity check-ins flag stalls instead.

- 1.16.25 (2026-10-11): model router: the bench lets Codex retry its own stream errors and names final errors by code.

- 1.16.24 (2026-10-11): Shared model router: tests cover the chunk wrappers' per-job time limits.

- 1.16.23 (2026-10-11): Shared model router: ranked judging calls a winner only on a statistically significant lead over 16 rounds; lower-effort and swap proposals are blocked when they trail.

- 1.16.22 (2026-10-11): Shared model router: new models read 'researched' after their release research pass instead of staying 'unprofiled'.

- 1.16.21 (2026-10-11): Shared model router: bench call time limit is now set per job; deep-thinker calls get 15 minutes so hard questions can finish.

- 1.16.20 (2026-10-10): Shared model router quota messages now read X% used / Y% left with reset times in US Eastern.

- 1.16.19 (2026-10-10): Shared model router: Codex prompts rejected as too large (input_too_large) now fail fast as a tooling failure, with no retry and an alert naming the prompt size and the limit.

- 1.16.18 (2026-10-10): Model router bench runs model calls side by side (default 32 at once) and asks both judges at the same time; a deep-thinker comparison drops from hours to minutes.

- 1.16.17 (2026-10-10): Model router usage reads as X% used / Y% left in the weekly report, limits CLI, and limit wait reasons; the weekly report adds a Codex usage line.

- 1.16.16 (2026-10-10): Model router re-checks Codex limits live when a stale reading says Codex is blocked, so a usage reset is seen without waiting for a Codex run.

- 1.16.15 (2026-10-10): Shared model router: DT_ROUTER_GUARD_OVERRIDE lifts the 95% quota guard for named vendors in one process, only on Danny explicit permission.

- 1.16.14 (2026-10-07): Shared model router scripts: declined effort swaps stay declined, one bench comparison at a time, research replies parse past a timestamp preface.

- 1.16.13 (2026-10-07): Model router bench: each Codex bench call saves the app-server weekly rate-limit snapshot as a fresh reading (ephemeral turns write no rollout file, so the spend stop had no Codex baseline and hit the call cap); the runaway call cap rises to 700, above a two-tier deep-thinker job. A rep whose first two attempts were vendor identity failures gets a third attempt.

- 1.16.12 (2026-10-06): Model router bench: per-call and per-tier timing, call counts and latency in telemetry, a bench ledger (state/bench/ledger.jsonl) recording cost, duration and quota per comparison; an undecided quality verdict no longer qualifies effort-down or swap proposals. Codex judge turns that send rendered images now pass the raw-evidence check (input_image), so Astra image judging works live. A spend baseline must be a reading observed within 10 minutes of the comparison start, so earlier jobs' use no longer halts a later comparison. A vendor-incident block now needs a status-page outage; degraded_performance is recorded but never blocks.

- 1.16.11 (2026-10-06): Model router: new-model bench comparisons run in the overnight cadence with the release research pass (one per job the model does not already hold), never from the daytime catalog check.

- 1.16.10 (2026-10-06): Model router: a triggered bench comparison with the same job, models, effort, bank and judges is run once (duplicates are logged, not re-run), and the nightly cadence no longer queues refresh research on its own; research runs only for a new frontier-vendor release or on Danny's call (run-router-cadence.ps1 -Refresh).

- 1.16.9 (2026-10-05): Model router benchmark: private task bank beside the router state, Aider and HLE importers, a Node test grader, ranked quality tasks judged blind by both judges, quality verdicts that gate swap, effort and tie proposals and are rechecked at approval, a per-comparison spend stop, and valid UTF-8 bench output. The in-repo bank is now 25 tasks, so answer sheets need fresh approval.

- 1.16.8 (2026-10-04): Resolve design review rounds at the hard difficulty tier so reviews keep high effort once difficulty tiers are approved.

- 1.16.7 (2026-10-03): Isolate model router benchmark calls from personal configuration, accept a single fenced answer with surrounding prose, and report first-attempt failures per model.

- 1.16.6 (2026-10-03): Preserve UTF-8 model prompts and responses across redirected process and PowerShell shim boundaries.

- 1.16.5 (2026-10-03): Correct model router starter-bank grading, fix judge effort and duration-aware usage pricing, bind proposal approval to current evidence, and retire the obsolete canary runner.

- 1.16.4 (2026-10-02): Correct model router grading for typed React notes and malformed ledger entities.

- 1.16.3 (2026-10-02): Make benchmark answers tool-free, reject shadow effort proposals, and ignore unrelated duplicate vendor status names.

- 1.16.2 (2026-10-02): Use active CLI discovery for benchmarks, disable inherited time reminders, and price cache writes explicitly.

- 1.16.1 (2026-10-02): Refresh a rejected automatic Codex catalog from the current CLI; preserve quota and fallback behavior.

- 1.16.0 (2026-10-02): Expand shared model routing with triggered internal benchmarking, Mac-local observation and concurrent outcome safety.

- 1.15.2 (2026-10-02): Isolate regression-suite Claude credentials and Codex sessions so live account quota cannot alter routing fixtures.

- 1.15.1 (2026-10-01): Consume shared model router diagnosis verdicts, vendor-incident failover, research and canary reliability, acknowledge support, and routing compliance reporting.

- 1.15.0 (2026-10-01): model router consolidation: both lanes resolve planning through the router (protected for complex), effort comes from the resolver and steps down one level from round 3, preflight resolves planning, skill text no longer names models or effort levels

- 1.14.7 (2026-09-30): model router: read Claude weekly usage from the OAuth usage endpoint (5-minute cache, token never stored) and move Claude jobs to their Codex backup at 95%, same as Codex; weekly cost report shows the Claude weekly and 5-hour readings

- 1.14.6 (2026-09-30): model router: price GPT-6.1 Sol and Sonnet 5.5 so reports and canary stop showing them unpriced; canary finds claude.exe when claude.ps1 is absent and strips the session timestamp stamp and markdown fences before grading, and the code-review grader judges the whole answer (Claude models were never canaried, and fenced code failed every code task)

- 1.14.5 (2026-09-30): Router: GPT-6.1 Sol replaces GPT-6 Sol as the Codex Sol rung; research retries transient Codex failures, keeps Codex error output, and checks Artificial Analysis for launch-day scores.

- 1.14.4 (2026-09-28): Model router alerts refuse real delivery from tests.

- 1.14.3 (2026-09-28): Frontier models run only on explicit request; no frontier escalation (model router v2).

- 1.14.2 (2026-09-27): Model router: research grades must be confirmed by two runs, the current pick keeps its place without evidence, older models need a higher grade, protected work only moves up, and evidence routing waits for approval.

- 1.14.1 (2026-09-27): Model-router research now sends its profile schema inside the prompt, so research runs produce valid profiles.

- 1.14.0 (2026-09-27): Route review model selection through the shared model router.

- 1.13.2 (2026-09-26): Codex complex reviews no longer auto-route to frontier models (GPT-6 Astra, Fable-tier cost); complex and light reviews resolve to GPT-6 Sol, preflight to Luna.

- 1.13.1 (2026-09-26): Claude-lane rounds and preflight record the exact model version that ran (resolved_model, models_used, total_cost_usd) via the shared claude-cli-result parser and fail closed on a family mismatch; the test suite now counts assertions instead of reporting a stale constant.

- 1.13.0 (2026-09-26): Codex review models are auto-selected from the live account catalog via the shared resolver (complex review = top rung, light review = second rung, preflight = last rung of the newest generation); hardcoded 5.6 pins and fallback lists removed.

- 1.12.1 (2026-09-19): Standardized Windows local file links per the shared local file-link contract (conventions.md).

- 1.12.0 (2026-09-06): Convergence gates from the 2026-09-06 audit of eleven reviews: script-enforced blocking policy in both invokers (high blocks any round, medium only rounds 1-2, low never; downgrades recorded in round metadata and review markdown, verdict recomputed); persist cap in evaluate-termination (a finding blocking in three rounds escalates to USER_DECISION instead of CONTINUE); verification-round prompt block from round 3 (verify prior commitments, new findings only at high severity); complex tier drops Sol to medium effort from round 3; complex cap 6 -> 4; security minimum checks in the shared dimension contract now apply only to artifacts with external actors or untrusted input.

- 1.11.0 (2026-09-06): Proportionality calibration: reviewer prompt binds blocking to the draft's stated stakes, requires smallest-change remediation with a stated reason for any new component, makes over-building an Economy finding, and makes the reviewer defend machinery it asked for; orchestrator defaults to the smallest fix (REJECT abstract possibilities, COUNTER mechanism-adding remediations), reconciles by minimal edit with a 1.5x accretion check, and recommends residual-risk finalization over cap extension for gaps inside review-added machinery.

- 1.10.0 (2026-08-30): Model-selection disclosure: Round 0 states the selected lane/tier model and a one-sentence reason in chat; deviations restate model and reason.

- 1.9.1 (2026-08-30): Shared references/plan-shape.md now specifies the required '## Build-intake revalidation' section and names skills/dt-plan/scripts/verify-plan-shape.ps1 as the producer-side gate; no change to this skill's own files.

- 1.9.0 (2026-08-30): Cross-family reviewer lane (invoke-claude-round.ps1: a Claude critic for Codex-authored drafts), complex-tier effort parity (Sol at high effort, 600s budget, recorded-reason deviations), settled-decision ledger (adjudicated findings auto-dispose on re-raise instead of re-asking Danny), rolling prompt context (condensed cumulative finding ledger replaces the full verdicts.json embed), Round-1 hard gate for the Build-intake revalidation table, and an explicit subagent cap-gate SendMessage contract.

- 1.8.0 (2026-08-11): Make the prompt-size guard a configurable budget (default 900000 bytes, -MaxPromptBytes or DT_REVIEW_MAX_PROMPT_BYTES) that warns at 80% instead of hard-failing a long review at a fixed 250000.

- 1.7.2 (2026-08-11): Warn at every prompt assembly when review-context.md exists but the draft has no Build-intake revalidation section, so the finalizer's requirement surfaces while the draft is still editable.

- 1.7.1 (2026-08-11): State the ambiguity-only field contract: missing_evidence and candidate_dimensions must be empty unless AMBIGUOUS_ROOT_CAUSE, so an ordinary evidence gap no longer trips semantic validation.

- 1.7.0 (2026-07-13): Structured review engine with deterministic finding lifecycle, authorization and termination state, hard process timeouts, integrity-bound prompt/finalization receipts, and fail-closed recovery.

- 1.6.2 (2026-07-12): Inherited the established pack-wide versioning policy and release gate.

- 1.6.1 (2026-07-12): Refreshed active pins to GPT-5.6 Terra for balanced/preflight work and GPT-5.6 Sol for complex rounds; retained explicit medium effort so global Ultra/Max settings cannot leak into review runs; removed Spark from shared fallback paths; made model/effort resolution fail closed and native exit/output validation explicit.

- 1.5.0 (2026-07-05): Single design doc at convergence only, named design-final-<slug>.md; per-round verdicts persisted to scratch verdicts.json for deterministic re-raise tracking; scratch cleanup is an explicit scripted finalization step.
