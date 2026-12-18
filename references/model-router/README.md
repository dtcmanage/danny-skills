# Model router operator reference

## Dispatch command

`<danny-skills>/scripts/model-router/dispatch.ps1` is the public category-based entry point. It
requires `-ProjectPath`, `-Category`, `-PromptPath`, `-OutputPath` and a one-line
`-SelectionReason` (up to 240 characters). Actual model calls require `-Live`.
The approved roster selects the lane and effort; a run pin selects its vendor's
lane. `-Lane codex|claude` prevents cross-vendor fallback.

Optional inputs preserve the lane adapters' behavior: `-ReadOnly`, `-AdHoc`,
`-Protected`, `-Scrutiny`, `-SingleDispatch`, `-Difficulty standard|hard`,
`-DifficultyReason`, `-RetryAtHardFrom`, `-EscalateFrom`, `-TimeoutMs`,
`-AllowOutputInProject` (Codex), and `-Json`. `-Model` is a recorded override
using the selection reason; frontier overrides also need an approved
`-FrontierRequest` and consume at most one launch, even if that launch fails.
When Danny names a frontier model himself, pass `-ByNameRequest` instead of a
request id: the selection reason must attribute a quote to Danny and the quote
must name the model, for example
`-Model fable -ByNameRequest -SelectionReason 'Danny asked by name: "use fable for this review"'`.
The row records `frontier_override: named-by-danny` and the quote in
`by_name_request`, runs as a single dispatch with no cross-lane fallback, and
refuses a non-frontier model or a combined `-FrontierRequest`.
`fable` and `astra` mean the newest release of that family: a frontier rung in
`ladders.json` with `track_latest: true` resolves (in `router-ladder.ps1`) to the
highest same-family version in the state `known-models.json` that is not marked
missing, falling back to the listed version. By-name dispatch, frontier requests
and their validation all read that resolution. To pin a release after a
regression, set that rung's `track_latest` to `false` and list the version.
Older Claude names such as `claude-3-opus-20240229` remain refused.

`-Attempt` defaults to 1; later managed attempts retain `-ApprovalOperation` and
`-RunFolder` authorization. `-LogicalTaskId` takes precedence over prompt
`RUN_ID` / `chunk_id` headers. Otherwise the full prompt path identifies an ad
hoc task; `-AdHoc` ignores pasted headers. `-PriorDispatchId` records explicit
attempt linkage. Started, finished and independently accepted remain separate
facts in `<OutputPath>.provenance.json` and the outcomes index. If indexing
fails, a pending path is retried by the next dispatch write or outcome update.

`<danny-skills>` is the resolved danny-skills repo root; quote script paths when substituting it.

Route work through `<danny-skills>/scripts/model-router/resolve-model.ps1`; request `-Json` for structured output. The roster contains five jobs, a first choice and an other-vendor backup per job, and a category-to-job map. The illustrator has no backup while only one image model exists. Each slot carries an effort (fast low, coder standard medium / hard high, deep thinker standard medium / hard high, writer medium, illustrator none) that the resolver returns and the wrappers pass to the CLIs.

Use the approved state `roster.json` when valid. An absent `roster.json` raises `router-roster-missing`; a `roster.json` that is invalid or not approved raises `router-roster-invalid` with the error text. In both cases, the resolver uses `default-roster.json`. `ladders.json` defines the per-lane escalation ladder. Vendor limits and recorded refusal blocks can move a job to its backup; drift moves a job to its approved backup. When no eligible model is available, the resolver returns `wait`.

Keep code in `scripts/model-router/` and committed configuration in `references/model-router/`. Runtime readings, proposals, registry, alerts, outcomes, and cost reports live in `DT_MODEL_ROUTER_STATE` when set, otherwise in the `model-router/state` sibling of the main checkout. Worktrees share that state folder.

Rebuild a roster from scratch with `pwsh -NoProfile -File "<danny-skills>/scripts/model-router/approve-roster.ps1" -Seed`, then run the same script with `-Show` to review the proposal and `-Approve` to approve it. Seeding alone leaves routing on the default roster.

The catalog check runs twice daily with a 30-second deadline. A failed check preserves the last good registry. A new non-frontier model is queued for release research; its job-scoped bench comparisons (one per job it could serve, never against a job it already holds) run in the overnight cadence with that release pass, not from the daytime check. Alerts show a chat line, try a private Discord DM, and fall back to email; delivered keys fire once. `update-outcomes.ps1` records performance and flags drift. Bench runs on new-model, research, drift and manual triggers; no monthly bench schedule. The weekly cost report compares subscription use with API-equivalent spend and DMs model use, frontier use, vendor quota use, Claude session use, and pending approvals.

Outcome writers share `Use-RouterOutcomeMutex` in `router-common.ps1`. Imports hold it before reading outcomes, the roster, drift marks and declines, through replacement and proposal updates; bench, research and build wrappers append through `Add-RouterOutcome`. Roster approval and proposal creation use the same lock so a concurrent import cannot overwrite an approval or decline. Alerts are delivered after releasing the lock. The persistent `outcomes.mutex` file is intentionally retained; its exclusive handle is released in `finally` or by the OS on process exit. Do not delete it while writers may be running. Contention waits up to 30 seconds, then raises `ROUTER_OUTCOME_MUTEX_TIMEOUT`; it never writes without the lock. This coordinates processes sharing one local state directory, not separate machines or non-cooperating manual writers.

## Gate acceptance and interrupt detection

A dispatch whose worker runs a release gate must declare it: pass `-GateLog <log path>`,
optionally `-GateKind quick|full` (default: read from the prompt's `-Quick`) and `-GateSha
<40-hex sha>`. The router appends a runner block to a temporary copy of the prompt telling the
worker to run the gate as `bash "<danny-skills>/scripts/model-router/run-gate.sh" "<log>" -- <gate
command>`. The runner writes the gate's output to the log and an atomic `<log>.exit.json` with the
real exit code; it does not trap SIGINT, so an interrupted gate leaves no exit file. After the
run, `Test-GateAcceptance` (`gate-acceptance.ps1`) passes only when the exit file is fresh and
says 0, the log has `release gate GREEN at <sha>` (and `quick gate GREEN` for quick runs), no
RED or interrupted line, its `summary:` file (when present) is green at the same sha, and the
worker sent no interrupt. The verdict lands in `gate_acceptance` in provenance and the outcomes
index through `Set-RouterDispatchAcceptance`; dispatch prints `GATE_ACCEPTANCE: PASSED <sha>` or
`GATE_ACCEPTANCE: FAILED: <reasons>` (stderr under `-Json`). A failed gate sets `pass=false`,
`failure_category=acceptance`, exits non-zero, and is terminal: no retry and no fallback. The
worker's own PASS claim is never evidence. A prompt with a `pwsh ... release-gate.ps1` command
line and no `-GateLog` is refused with exit 2 (`DISPATCH_GATE_UNDECLARED`) unless `-NotGateRun`
is passed; a prompt that only mentions the path is not refused.

Every dispatch also scans the worker's own log with `Find-WorkerInterrupt`
(`<danny-skills>/scripts/worker-interrupts.ps1`): the Codex rollout for `write_stdin` Ctrl-C/Ctrl-\ and
`kill`/`pkill`/`killall` commands, and the Claude transcript (located from the wrapper's
`claude_session_id`) for `KillShell`/`KillBash`/`TaskStop` and kill commands. Provenance records
`worker_interrupts`, `interrupt_scan` (`scanned=false` when the log is missing or unreadable) and,
when any were found, the warning `WORKER_SENT_INTERRUPT`. Outside a declared gate run this is a
warning only. The worker rule from `Get-WorkerSessionRule` tells every worker never to signal a
gate, test suite or build, to wait with long waits, and to report a stuck command with its log
tail (AI-179).

## Proposal decisions on Command Center

Pending tie, effort, roster and frontier proposals are filed to Command Center
automatically after bench runs, roster decisions and both cadence modes. Each
item includes the evidence report, decision commands and a review starter prompt.
Reruns reuse the same proposal instance; approved, declined, revoked, superseded
or removed proposals close their open items. Command Center failures are best
effort and recorded in `state/proposal-items.log`.

`sync-proposal-items.ps1 -DryRun -Json` previews pending items without calling
Command Center. Non-live state directories require an explicit `-CcCommand` or
`DT_ROUTER_CC_COMMAND`; test fixtures never call the default CLI. Roster
`latest.json` can be a pointer or a roster object. Approved objects, invalid
proposals and changes already applied by a later approval are not pending;
partial approvals retain outstanding changes. The CLI has no general roster
decline verb: `-DeclineDrift -Job` keeps current choices after drift alerts.

## Failure alert deduplication and probe recovery

The Codex and Claude chunk wrappers pass the vendor and original error text to
`<danny-skills>/scripts/model-router/send-router-alert.ps1` after the existing retry
is exhausted. Delivery is deduplicated across dispatch IDs using a SHA-256 digest
of the vendor and normalized error (ANSI removed, whitespace collapsed, trimmed,
case folded). Different vendors and different remaining error text stay distinct.
Probe and substantive-work alerts have separate scopes, so neither hides the
other or prevents a recovered probe from alerting again.
Only successful deliveries suppress another delivery, for 60 minutes measured
from the last delivery; suppressed calls do not extend that rolling window.
Other callers retain their existing exact-key deduplication.

The one-hour deduplication view is reconstructed from the existing alert ledger;
there is no additional growing cache or state file. Suppressed calls append no
rows. Keep the existing alert history and outcomes archive retention: old rows
remain available for audit and unresolved work, but cannot suppress a new
vendor/error delivery after an hour. Delivery, recovery, and manual acknowledge
use the same existing alert mutex, including abandoned-owner recovery. Automatic
recovery waits behind an in-flight delivery so its success signal is not lost
to the sender's busy timeout.

Only a successful launched `-Preflight` in either chunk wrapper completes probe
recovery. Ordinary work, failed probes, and `-ValidateOnly` do not. Recovery
appends local `acknowledged` events with reason `probe-recovered` for that
vendor's delivered probe failures predating the successful preflight's start.
It sends no recovery message. A later failure can alert immediately. Non-probe
work stops and other vendors remain unresolved. Legacy alerts without probe
metadata require exact dispatch UUID evidence from the wrapper's `:preflight`
outcome in the active ledger or its existing outcomes archives; ambiguous rows
stay untouched. The weekly report consumes these acknowledgements normally,
so recovered probe failures need no manual acknowledge.

Test without delivery using disposable `DT_MODEL_ROUTER_STATE` and stub transport:
`<danny-skills>/scripts/model-router/tests/test_alert_recovery.py` covers the
rolling window, concurrency and recovery boundaries, and
`<danny-skills>/scripts/model-router/tests/test-consumer-wiring.ps1` exercises
both wrapper preflight paths with fake vendor CLIs.

## Difficulty tiers

Coder and deep-thinker default to `standard`; request `-Difficulty hard -DifficultyReason "<single-line reason, at most 240 characters>"` for hard work. Difficulty is lowercase in results and wrapper provenance; fast, writer and illustrator return null. A job without tier objects uses its scalar at both difficulties and treats tie evidence as standard.

Each tiered slot still requires its scalar `first_effort` / `backup_effort`, equal to the corresponding `first_efforts.standard` / `backup_efforts.standard`. Validation rejects mismatches and missing scalars; writers update both together. Defaults are medium at standard and high at hard for both tiered jobs. Legacy approved rosters remain unchanged until approval.

Use `approve-roster.ps1 -ApproveTiers -Job <deep-thinker|coder>` to adopt the default tiers for one job. Approval requires both models to match the default roster and records the previous scalars. `-RevokeTiers -Job` removes the tier objects and restores those scalars. Other jobs and model picks stay as approved. `-Show` retains scalar columns beside standard/hard columns and marks unmigrated tiered jobs "tiers not set". Seed reports show both efforts.

Inside dt-build's two-attempt budget, a standard first attempt retries with `-RetryAtHardFrom <failed model> -DifficultyReason "<reason>"`, retaining that model at hard effort. A first attempt already at hard retries with `-EscalateFrom <failed model> -Difficulty hard -DifficultyReason "<reason>"`, moving one non-frontier rung. A category without tiers (unprotected `mechanical`, which routes to the fast job) retries with `-EscalateFrom <failed model>` as before. Legacy callers without difficulty flags keep their escalation behavior. Like `-EscalateFrom`, `-RetryAtHardFrom` does not apply drift marks without `-Lane`; a constrained lane applies drift and may wait.

Bench caller effort overrides (including build-roster slot efforts) take precedence over roster tiers. Without an override, only coder and deep-thinker use roster tiers. The committed bank has no beyond tasks; the engine retains beyond support at hard effort, reported and never gating. Bank edits invalidate golden approval. Relabel proposals are skipped when standard and hard efforts are equal.

## Main-session delegation

Every session that hands generic work to another model starts it through `dispatch.ps1` with a named category; the session model is never inherited. Fixed lanes stay on their own scripts: dt-review invokers, `request-frontier.ps1`, dt-build's managed attempts through its wrappers, and dt-image-gen. Ad hoc Claude workers have `WebSearch` and `WebFetch`. Context passes in the prompt file. Work that needs an MCP server or the live conversation stays in the parent session. Long work starts as a dt-job job. `dispatch-guard.py` is live on SNOWWHITE (installed 2026-11-06) and not installed on the Linux session host (CT202, `/home/danny/Claude/settings.json`) as of 2026-11-22; it is re-enabled there after the Codex-lane fixes merge, with `guard-settings.ps1` building the Linux command. `dispatch-guard-release.md` holds its release steps and surface labels. The category guide, the cheap-first rule (collecting is `mechanical`, interpreting is `analysis`; round up only when the result cannot be checked), and worked examples live in `/home/danny/Claude/_Claude-Workspace/00_Resources/model-routing.md`, loaded through the root `CLAUDE.md` rule (2026-09-30). Roster note: coder is Codex-first by policy since 2026-09-30. Weekly use is observable for both vendors; at 95%, a job moves to its other-vendor backup.

## Quota readings

Router `used_percent` is percent **USED**; the Codex UI shows percent **REMAINING**.
`left_percent` is `100 - used_percent`, floored at zero (null when usage is unknown).
Read `usage` as `X% used / Y% left`; human messages append reset times in US Eastern (ET).
After a manual Codex reset, the new window has a later `resets_at` (router `resets_at_utc`);
readings from the old window are stale. Use the newer live/app-server reading.
The CLI retains its legacy `reason` values and JSON `resets_at_utc` for compatibility.

## v2: one roster across both vendors

v2 routes delegated work from a short roster (at most 6 job-default models) defined in `roster-schema.md`. Twelve categories map to five jobs: `mechanical` to fast; `routine-coding`, `complex-coding`, and `ui-frontend` to coder; `code-review`, `planning`, `deep-research`, `math`, `analysis`, and `classification-escalation` (File Sorter's second-tier classification pass) to deep thinker; `long-form-writing` to writer; `image-generation` to illustrator. Each job has a first choice and a backup on the other vendor. Frontier models are never on the roster.

A caller that passes `-Lane` gets that lane's member of the pair or a `wait`. A caller without a lane gets the first choice, or the backup when the first choice's vendor is blocked, unselectable, or drifting. `vendor-limits.ps1` reads Codex weekly use from local session logs. For Claude it uses the `claudeAiOauth.accessToken` in `.credentials.json` under `CLAUDE_CONFIG_DIR` (falling back to `~\.claude`) and picks the source by the token's `scopes`: a token with `user:profile` reads `GET https://api.anthropic.com/api/oauth/usage` (`anthropic-beta: oauth-2025-04-20`; `seven_day.utilization` and `five_hour`); an inference-only token, such as the long-lived `claude setup-token` token on CT202, sends a one-token Haiku request and reads the `anthropic-ratelimit-unified-7d-*` and `-5h-*` response headers that Claude Code itself reads (fractions converted to percent; source `inference-headers`). The weekly figure is the all-models limit (the header's representative claim is `seven_day`), matching "All models" in the Claude app. The server sends 5-hour headers only while a 5-hour window is being reported, so `session_percent` can be null. `refresh-claude-usage.ps1` refreshes the cache hourly at :23 ET on CT202 (systemd user timer `model-router-claude-usage`, registered by `register-router-schedules.ps1`) and exits 1 when it gets no fresh reading; Command Center v2's `/host/usage` reads the cache. The router reads `seven_day`; at 95% or more either vendor is blocked and the job moves to its other-vendor backup. Claude readings are cached in `<state>/claude-usage.json` for 5 minutes. The router never refreshes or logs the token; a missing or expired token produces no reading and does not block Claude; a failed request falls back to the last cached reading, or to no reading when none exists. A recorded limit refusal also blocks that vendor until reset. If both vendors are blocked, the resolver returns `status = wait`, never a weaker model. On Danny's explicit approval, `<danny-skills>/scripts/model-router/guard-override.ps1 -Vendor codex,claude -Reason "<approval>"` writes `<state>/guard-override.json`, which lifts the guard to 100% for those vendors for every process on the host (directors, coordinators, builders, workers) until the vendor's weekly reset or `-Hours`; `-Show` lists grants, `-Clear [-Vendor x]` ends them. Recorded limit refusals still block. `DT_ROUTER_GUARD_OVERRIDE` remains a per-process variant. The 5-hour Claude session figure appears only in the weekly cost report.

Research runs per category (`run-router-research.ps1 -Categories`), reading the named sources in `benchmark-sources.json` and storing readings under `<state>/readings/`. A category reply is one JSON object; a code fence or any preface before the first brace (every Claude reply on 2026-10-07 opened with a `[HH:mm:ss]` stamp) is dropped before parsing. `build-roster.ps1` turns readings into a proposal: two independent comparable leads and no trail win a category; the job's primary category decides a multi-category job; a change needs two consecutive conclusive passes that covered the job; the fast job clears a quality floor, then the lower list price wins. A change sends one Discord DM and writes a report under `<state>/roster-proposals/`.

Manage the roster with `approve-roster.ps1`: `-Show`, `-Approve` (uses the approved roster), `-Revoke` (clears approval and uses the default roster with an alert), and `-DeclineDrift -Job <job>` (keep the first choice after a drift alert). Drift on a first choice sends that job to its approved backup until Danny approves the swap proposal or declines it.
Use `-Approve -Jobs fast,coder` to approve only named jobs when a full proposal exceeds the six-model cap.

The Linux session host CT202 owns roster proposals, approvals, publication, outcome import, research, benchmarking, cadence, reporting and frontier requests. SNOWWHITE (Windows) and Mac are read-only observers of the published roster. At ship, register the systemd user timers from the **main checkout** with `pwsh -NoProfile -File "<danny-skills>/scripts/model-router/register-router-schedules.ps1" -Apply`. They run the weekly cost report on Monday at 07:00 ET, the full research cadence daily at 01:00 ET, and the model-release check daily at 13:00 ET. The registrar resolves the primary checkout through Git common-dir metadata even when invoked from a worktree. Without `-Apply` it returns a plan without writing files. `-UnitDir` overrides the unit directory and `-NoSystemctl` writes units without enabling timers for tests. Research runs only for a new frontier-vendor release (and its confirmation and follow-up passes) or on Danny's call. Refresh research (drift marks, readings older than six months) is queued only when the cadence is run by hand with `-Refresh`; the schedule never queues it (2026-10-06, after nightly re-queued refreshes repeated the same comparison).

From the repo root, run:

```powershell
Get-ChildItem scripts/model-router/tests/*.ps1 | ForEach-Object { pwsh -NoProfile -File $_.FullName; if ($LASTEXITCODE -ne 0) { throw "Failed: $($_.Name)" } }
pwsh -NoProfile -File "<danny-skills>/scripts/verify-versioning-policy.ps1" -BaseRef main -Json
pwsh -NoProfile -File "<danny-skills>/scripts/verify-skill-junctions.ps1" -RepoRoot "<danny-skills>" -Json
```
# Internal bench research gate

Research proposals stage candidate comparisons outside the outcome writer mutex.
After comparisons, publication reacquires the mutex and checks the complete roster
job identity, including model picks and efforts. A changed identity rejects the
staged result with `BENCH_STALE_ROSTER`.

One comparison runs per state root at a time: `Invoke-RouterBench` holds
`bench/bench.lock` (holder described in `bench/bench.lock.json`) and a second
caller, manual or cadence, waits with a stderr notice until it is free or four
hours pass (`-LockTimeoutMs`); the OS drops the handle on exit, including a crash.
Each rep gets two attempts; an unknown second attempt stays unknown, except
a vendor identity failure (the CLI answering on a different model, which the
bench rejects) earns a third attempt. A declined effort swap stays declined: `-DeclineEffort` records the swap and its
evidence identity (bank, judges) in `effort-declines.jsonl`, and no comparison,
reused or fresh, re-files that swap while the identity is unchanged; a new task
bank or judge pair makes a new proposal. UNKNOWN blocks publication even in shadow mode and for writer. Approved-bank
fast, coder and deep-thinker failures block publication; writer and shadow results
are advisory. Equal results are reported as tied; otherwise the better model is decided by pass count, then fewer fabrications, then fewer first-attempt failures;
a one-task candidate deficit remains visible in the proposal evidence with the
bench report path. Bench and historical canary outcomes do not enter real drift
rate calculations. Pending roster detection includes both slot efforts.

Triggered comparisons stage outside outcome locks and revalidate roster model and effort before publication. Research offers incumbent effort-down even when it keeps the model. New-model checks retain release and day-seven research queues and refresh known frontier judges in bench/judge-config.json. Every triggered comparison is recorded in bench/trigger-log.jsonl with its requested identity (bank hash, judge pair, judge effort). A comparison whose job, candidate, incumbent, effort and identity already have a completed row is not run again: it logs a `duplicate` row and reuses the saved result from bench/triggered/, so a combined drift proposal still carries every job's evidence. Failed or unknown rows do not count as completed. Unknown alerts use stable identities. Weekly rubric reminders apply to the current bank and judge pair; rubric correction changes the bank hash and returns golden approval to shadow mode.

Use approve-roster.ps1 -ApproveEffort, -DeclineEffort or -RevokeEffort with -Job for separate effort proposals; approval and revocation revalidate exact model and effort; decline can close stale proposals. Coder and deep-thinker jobs without tier objects file no effort proposals and refuse effort approval or revocation until `-ApproveTiers -Job <job>`. Tier approval supersedes pending legacy proposals. The default roster routes deep-thinker standard work at medium effort.

## Private tasks and discrimination

The bench reads the committed tasks alongside a private bank at
`<state-parent>/bench-private-bank/<task-id>/`, beside the router state directory.
The private bank stays outside this public repo. A duplicate task id in the two
banks is an error. Golden review lists both banks and marks private tasks.
The combined hash includes every private file; adding, changing or removing any
task resets golden approval. An absent or empty private bank keeps the original
committed-bank hash. A missing or unreadable previously approved private bank is
named in the report.

Use `<danny-skills>/scripts/model-router/bench/add_task.py --state <state> --problem <file>
--answer <file> --job <job> --grader <exact|numeric> --difficulty <standard|hard>`
to add a private task. It creates the task folder and refuses to overwrite one.
`import_aider.py --source <local-clone> --ids <ids-file> --state <state>` imports
selected synthetic or licensed Python and JavaScript exercises as hard coder
tasks. `import_hle.py --source <local-jsonl> --ids <ids-file> --state <state>`
imports selected text-only exact-answer questions as hard deep-thinker tasks;
image and multiple-choice questions are skipped. Both importers refuse a bank
inside the repo. Check the source terms before importing. Never commit borrowed
exercise or question text, answers, imported tests, private bank files, source
exports, credentials, or reports that contain borrowed text.

Python exercises use the existing pytest grader. JavaScript exercises use
`nodetest`, a small dependency-free runner for the supplied test syntax and
matchers, with a timeout and no network. Its result reports skipped tests.
Golden review remains required before either kind of imported task can gate a
proposal.

A task that every tested configuration fails is reported as uninformative and
does not count toward parity. A private task that every configuration passes on
every rep in two consecutive completed runs of the same job and tier appears under
`proposed_drops`; Danny confirms removal, and the bench never removes it itself.
A tier without informative results is marked `insufficient_evidence` and cannot
support effort or tie proposals. A decided quality comparison supplies evidence
for effort-down and effort-up, even when pass counts do not separate the efforts.

## Ranked quality and proposals

Ranked tasks compare candidate and incumbent answers against the task's criteria.
Both frontier judges see the answers unlabeled, in a recorded random order.
SVG and HTML answers are rendered for judging. Results record each rep, judge
disagreements, invalid replies and the quality verdict: `candidate_better`,
`incumbent_better` or `no_difference`. Ranked tasks do not change pass counts.
Each verdict names the job, tier and both model-and-effort configurations.
For coder and deep-thinker, read the matching entry under `tiers`; the top-level
`quality_verdict` is null.

An unavailable answer is a draw (`answer_unavailable`), never a quality loss.
Unavailable judges, invalid replies and split judge votes also produce draws.
Draws alone do not establish a decided verdict. `no_difference` supplies tie
evidence only when at least one rep has both judges answer `no_difference`, or
the sides have actual wins that balance. A render failure loses that side's rep;
both renders failing is a draw.

The verdict narrows or adds proposals as follows:

- A model swap still needs the pass-fail gate and the existing winner conditions;
  it is blocked when the candidate loses on quality at any measured tier, and
  when the tier has ranked tasks but its verdict is undecided (judges unavailable,
  invalid replies or splits only). Draws never qualify a swap.
- Effort-down compares the lower effort as candidate with the current effort as
  incumbent. A quality loss blocks it, and so does an undecided verdict at a tier
  with ranked tasks. The writer never proposes effort-down.
- Effort-up compares the higher effort as candidate with the current effort as
  incumbent. A quality win can propose the higher effort when both pass-fail
  tables are known and the higher effort has no fewer passes, including equal counts,
  for coder, deep-thinker or writer, only at the measured tier. For the writer,
  strictly better means winning this quality verdict.
- A tie needs the existing parity conditions plus a decided `no_difference`.
  An insufficient-evidence tier cannot file a tie.

When a tier has no ranked task, its verdict is null and the previous proposal
rules apply. Each proposal that uses quality records its verdict, tier, both
configurations and run id. Approval re-reads that run's matching verdict and
refuses a changed tier, configuration, unsupported verdict or bank hash.
Proposals from before quality evidence was recorded retain their previous
approval behavior. Nothing changes routing without Danny's recorded approval;
resolving a model remains a lookup.

## Comparison spend stop

At the start of each job comparison the runner records both vendors' weekly
use, then reads them again between tasks. A move of more than 5 percentage
points by either vendor halts the comparison; exactly 5 points can continue.
A baseline must be a reading observed no more than 10 minutes before the
comparison started (`spend_baseline_max_age_minutes`); an older reading would
charge earlier jobs' use to this comparison. When a vendor starts without such a
reading, the runner rechecks between tasks and takes its first fresh reading as
that vendor's baseline. The 5-point rule
applies to each vendor once its baseline exists. While either baseline is missing,
a cap of 700 model calls, including answer and judge calls, applies across the
whole comparison and all its tiers. If a vendor's reading is later lost, that
vendor keeps its baseline and also goes under the cap, counted from the call
where the reading was lost, until a fresh reading returns. A reading more than
5 points below a vendor's baseline is treated as a weekly reset: it becomes the
new baseline and the report records the reset. The cap is a runaway guard: at
700 it is above every full comparison (a two-tier deep-thinker job makes about 550 calls), so it stops only a comparison that has
grown well beyond the current bank. After the last task only the 5-point rule is
applied, so a comparison that finished is not discarded for reaching the cap.
The report's Codex quota column shows the weekly window. Readings marked stale, with future timestamps
or older than 6 hours are unavailable. Codex use comes from the 10080-minute
weekly window; the 300-minute window is not spend-stop evidence. Codex rollout
files are written only by interactive sessions, so each bench Codex call also
saves the app-server's weekly rate-limit snapshot to
`<state>/readings/codex-appserver.json`; `Get-RouterCodexUsage -Weekly` returns
whichever of that snapshot and the newest rollout reading was observed later.
`spend_stop_points`, `spend_stop_model_calls`, `spend_reading_stale_hours` and
`spend_baseline_max_age_minutes` in `bench-config.json` default to 5, 700, 6 and 10; a persisted
`<state>/bench/judge-config.json` that lacks these keys takes them from
`bench-config.json`. Reports record the rules in force,
each baseline and its time, latest readings and call count. A halted comparison
marks its report and any completed per-tier reports `halted`; discrimination
history ignores halted runs. It files no proposal and exits without error so the
next job can still report.

## Bench ledger and timing

Every model call records `started_at_utc` and `duration_ms`; every tier records
`started_at_utc`, `finished_at_utc` and `wall_seconds`, and a multi-tier job sums
them. Per-vendor telemetry adds `calls`, `answer_calls`, `judge_calls`,
`dispatch_failures` and `duration_ms` (`total`, `p50`, `p95`, `max`) beside the
existing token, priced-cost and quota readings.

The engine appends one row per finished tier to `<state>/bench/ledger.jsonl`
(halted comparisons append the tiers that completed). A row carries the job, tier,
trigger, both configurations, bank hash, judges and judge effort, gate, verdict,
tasks passed per table, answer reps, wall time, and per vendor the call counts,
tokens, priced dollars, call latency and weekly-quota points moved. Reports stay
the evidence; the ledger is the long-run statistics record for assessing cost,
duration and quota per comparison over time.

```bash
cd "/home/danny/Claude/_Claude-Workspace/Skill Creation/danny-skills/scripts/model-router/bench"
python3 bench_ledger.py --state "<state>" --summary
python3 bench_ledger.py --state "<state>" --backfill "<run>/report.json"
```

Backfill skips run ids already in the ledger. Ledger writes never fail a
comparison.

## Approved quota ties

A non-shadow tied bench run files `<state>/tie-proposals/<job>.json` for standard ties
and `<state>/tie-proposals/<job>-hard.json` for hard ties, only when
its two tested model-and-effort configurations equal the roster job's first and
backup configurations. It records `type: tie`, `status: pending`, `job`, `tier`,
`configurations` (candidate and incumbent, each with model and effort), `run_id`
and `bank_hash`. Identical pending, declined, approved or revoked evidence keeps its
original proposal, status and run ID; a later tied run does not ask again.
Use `approve-roster.ps1 -ApproveTie -Job <job>` to approve it,
`-DeclineTie -Job <job>` to decline it, or `-RevokeTie -Job <job>` to remove
approved tie evidence. Hard ties require `-Difficulty hard` on all three actions. Approval revalidates both models, both efforts and the
current task bank; it leaves first and backup unchanged.

The optional roster job field `tie_evidence` carries `tier`, `configurations`,
`run_id`, `bank_hash`, and `approved_at`. It is published with the roster.
The supported tiers are `standard` and `hard`. Full and `-Jobs` roster approval preserve
existing tie evidence when both models and efforts are unchanged, and drop it
when either slot changes. Evidence becomes void if either model, either effort,
or the bank hash changes. The bench records `bench/bank-hash.json` with
`task_bank_sha256` and `written_at` at run time and whenever golden approval is
written. Tie evidence is checked against the bank hash recorded at the last
bench or golden-review run; edits to the bank take effect at the next such run.
Resolve reads that file without starting Python. An absent hash file skips the tie without an alert; the Mac never runs the bench and never applies ties. A present unreadable or mismatched hash voids the evidence with the existing `roster-tie-invalid:<job>` alert.

With valid approved evidence and none of `-Lane`, `-EscalateFrom` or `-RetryAtHardFrom`, the tie-break
reuses local weekly readings after the resolver's ordinary block evaluation.
Claude's normal 5-minute refresh and credential-identity check remain in place;
when that path is not evaluated, only an identity-validated local weekly cache
may be reused. Codex uses whichever of primary or secondary has `window_minutes: 10080`;
a 300-minute window or a window without `window_minutes` is not weekly evidence.
Missing readings, failed credential identity,
nonweekly windows, future timestamps or readings older than 6 hours keep first
choice. Both percentages are rounded to one decimal, with midpoints away from zero,
before comparison: a strictly greater than 5.0-point difference selects the lower-use vendor, while
exactly 5.0 or less keeps first choice. Both observation times use the same US
Eastern format, and the reason describes the final chosen model after overrides.

Lane, drift, escalation, 95 percent quota blocks, vendor incident blocks and
protected handling retain precedence. A vendor incident block needs a monitored
status-page component in outage (`partial_outage`, `major_outage` or
`under_maintenance`) at the time a dispatch fails; `degraded_performance` is
recorded in the diagnosis (`checks.status = degraded`) but never blocks, because
vendors leave it standing for days while calls succeed. The block clears when the
component is no longer in outage. Ordinary Claude usage refreshes, stale
incident recovery and the bounded Codex catalog retry retain their existing
behavior. A tie-selected vendor and a catalog fallback undergo the ordinary
block evaluation, including its bounded Claude refresh. The weekly comparison
itself adds no network or model call.

# Claude output integrity (M03, 2026-11-05)

Caller grep rerun across `scripts/` and `skills/` for `claude.*-p`, `'-p'`
argument arrays, and `--print`; comments, parser diagnostics and fake CLI tests
are not production callers. All five production callers are accounted for:

| Caller | Result handling | Status |
| --- | --- | --- |
| `<danny-skills>/skills/dt-build/scripts/invoke-claude-chunk.ps1` | JSON result, including preflight and retries | Uses `New-ClaudeCliInvocation` settings arguments and byte-exact `ReadResult`; cleans temporary settings in `finally`. |
| `<danny-skills>/skills/dt-review/scripts/invoke-claude-round.ps1` | JSON preflight and round | Both use the helper; strict prefix rejection precedes round JSON parsing. |
| `<danny-skills>/scripts/model-router/run-router-research.ps1` | JSON research result | Uses the helper and verifies the selected model family; cleans settings on success, failure and timeout. |
| `<danny-skills>/scripts/model-router/bench/run-bench.ps1` | JSON / image stream JSON | Already uses `--safe-mode`, which excludes plugins; unchanged. Retained canary tasks `code-review-planted` and `pelican` are task-bank entries. `Invoke-RouterTriggeredComparison` calls `Invoke-RouterBench`; the engine's task dispatch returns through `Invoke-BenchDispatchCall` to `Invoke-BenchCli`, including parallel runspaces, using the same safe-mode arguments. No separate canary CLI launcher exists. |
| `<danny-skills>/skills/dt-build/scripts/launch-managed-coordinator.ps1` | Appends plain stdout/stderr to coordinator log | No JSON result reader or exact response check. It checks process exit and capacity text only; not exposed to the result-prefix defect. Keeps its existing coordinator hook settings. |

Coordinator-run evidence lives under
`model-router/dispatch-repair/.dt-build/router-dispatch-repair-20261105/probes/`:
`claude-output-1/result.json` proved `settings-plugin-off` preserved exact UTF8
text and model identity, and recorded a PreToolUse deny from a hook placed in
the override file itself. Stream JSON retained the timestamp and failed.
`m03-hook-inherit/guard-debug.log` shows Danny's configured read guard firing
on PreToolUse and PostToolUse for a Read inside a real wrapper-launched worker
using the production settings shape. Inheritance of configured hooks was shown
by firing. The unattended exemption through `CLAUDE_CODE_SESSION_ATTENDED` is
inferred by elimination: the probe cleared the three exemption variables and
the payload has no `agent_id`; the variable itself was not measured. A real deny
from a configured guard belongs to M05. `m03-claude-output/result.json` is the byte-exact live
record: output bytes `4F4B` (`OK`), plugin active, PATH and settings unchanged.
Production settings contain only
`enabledPlugins.message-timestamps@zoharbabin-claude-tools=false` in the temporary
override. A prefixed result fails the shared parser; research and benchmark
parsers also reject prefixed replies, including fenced JSON. No timestamp
stripping is supported. Removing brace extraction in `run-router-research.ps1`
also rejects prose-wrapped JSON on both research lanes.

Read-only measurement found 10 of 10 retained research failure artifacts with
the line-start signature `^\[\d\d:\d\d:\d\d\] ` under the live router state's
`research-failures/`: 10 files scanned, 10 signature matches, all from one run
on 2026-10-07 between 1:00 and 1:17 AM ET. The signature occurs in the saved
reply after the alert key and parse error, rather than at byte zero of the file.
The retained count includes Codex logs and was not split by vendor. A rescan also
matches M03 attempt 3's own builder log, which echoes fixture text and is not a
real result.

A separate scan of 2,111 retained stream logs found 0 timestamp-prefixed
`result` strings. That count has limited historical coverage: the chunk wrapper
saves stdout only on a parse failure, and the old parser accepted prefixed
results. The verifier's later scan found a stdout section in only 18 of 2,113
logs. Retained prefixed successes do exist in `bench-math-saved-answers.json`
(`call-059`, `call-060`) and `bench-ddq-response.json` (`call-034`). Both scans
included hidden and ignored files. These are retained-artifact counts, not
claims about replies deleted or never retained.

# Frontier requests

Frontier requests are owned by the Linux session host CT202; SNOWWHITE and Mac never raise them.

For a coder or deep-thinker piece that failed at hard effort (or has disagreeing
hard-tier answers), run `<danny-skills>/scripts/model-router/request-frontier.ps1 -Category <category>
-ProblemPath <file> -AttemptPaths <attempt-files> -AttemptVendor <codex|claude>
-StateDir <state>`. It makes one read-only scrutiny call on the other vendor's
deep thinker at high effort, using the canonical prompt envelope. Invalid or
uncited frontier verdicts become `retry_with_guidance`; `decompose` and retries
create no request or alert.

Only `needs_frontier` records `frontier-requests/<id>.json` and sends one keyed
alert. The request proposes the job's first-choice vendor's frontier model at
high effort, with a bounded problem summary, attempt hashes, scrutiny, and quota
note. The piece waits. Danny approves with `approve-roster.ps1 -ApproveFrontier
-RequestId <id> -Model <exact-proposed-model>`, or declines with `-DeclineFrontier
-RequestId <id>`. Both record the decision time.

`resolve-model.ps1 -Category <same-category> -FrontierRequest <id>` implies hard.
Pending waits without fallback; declined asks for decomposition. Approved requests
must include the decision time and matching named model, still marked frontier
in `ladders.json`. Consumption is locked and atomically recorded as used before
returning the model, permitting one dispatch. Unknown, mismatched, malformed, or
used requests fail closed. Ordinary difficulty and escalation never select frontier.

Resolve with `-FrontierRequest <id>`, then pass the returned model and the same
`-FrontierRequest <id>` to the lane wrapper through `-Model`, with a recorded
`-SelectionReason`. The resolver reserves approval; the wrapper may launch it
once. A refusal before CLI launch releases that reservation. A launched dispatch
consumes approval even when execution fails. A second launch is refused.
The scrutiny call runs without tools (Claude uses default permissions;
Codex uses the read-only sandbox).

# Quota observation and reset history

`vendor-limits.ps1` captures successful vendor responses before its existing routing-only
zero-at-expiry adjustment. Routing outputs, cache fields and the 95% guard are unchanged.
`quota-history.ps1` sends an envelope to the standard-library `quota_history.py` ledger.
Persistence uses the existing Linux owner gate; Mac/Windows observers do not write this
ledger. The explicit account profile is `danny-local-owner`, never a credential/token hash.
This profile assumes Danny's single account per vendor; before switching accounts, give
the collector a distinct explicit profile in code rather than mixing account histories.

Claude endpoint keys (including optional model/feature windows), all exposed unified
utilization/reset headers, Codex account `rateLimitsByLimitId` pools plus the legacy
pool, primary/secondary windows, and individual spending-limit windows are retained.
Shared pools remain shared; `normalModelSlug` is reported metadata, not a new quota.
Known Claude five-hour/seven-day aliases (including model/feature suffixes) share
canonical endpoint-style IDs across sources; sanitized metadata retains the vendor window name.
The existing bench saver contributes its exposed weekly snapshot only, with pool
`unreported` because that legacy contract does not carry a pool ID. Normal Codex
rollout reads capture the last vendor envelope from each file already inspected (at
most the existing three recent files), labelled `cache`, without additional log walks.
Claude cache-only reads add no new observation; they never submit routing's synthetic zero.

Each observation records original observation and collection timestamps in UTC, vendor,
profile, stable pool/window identity, reported scope, percentages, reset deadline,
source, fresh/cache/backfill provenance and allowlisted vendor metadata. No request
headers, tokens, credential locators or full session text enter the ledger. Live sources
do not expose their own observation timestamp, so response collection time is used;
rollout observations retain the source timestamp. Missing limits stay unknown.

`quota-history.sqlite` holds 90 days of observations/events. Older facts move into
`quota-history-archive.sqlite` during writes, without deletion of historical facts.
Only the latest comparable observation per pool/window remains in the baseline table.
SQLite serializes callers; observation dedupe, baseline updates, event insertion and
archive moves commit atomically across both databases (rollback journals). Keep both
files when backing up. Normal analysis excludes archives; `--include-archives` opts in.
Writers consult archive IDs for dedupe. Archive-inclusive readers deduplicate both
observations and events by immutable fact ID if archival commits between reads.
No history size cap is imposed.

Same source timestamp/value is deduplicated across cache paths. Out-of-order readings,
same-time corrections, invalid percentages, future observations and already-expired
vendor deadlines are retained with explicit status and cannot replace the comparable
baseline. Missing windows do not erase it. Cached synthetic values are never ingested.

Events preserve old/new percentages and deadlines, observation interval, reason and
confidence. `schedule_change` means no observed usage restoration. `unexpected_drop`
and `unexpected_drop_deadline_change` mean a possible extra reset or counter correction.
`scheduled_consistent` means a drop across the expected deadline; sparse sampling cannot
separate an ordinary rollover from additional resets. Cause is always `unknown`: counters
cannot prove a promotion, payment, manual action or even distinguish correction from reset.
Unknown old/new fields yield observations without an inferred event. Sampling does not
support continuous blocked-minute calculations. ET text handles DST; storage stays UTC.
Weekly reports include current ET week ledger event counts by vendor, separately
labelling unexpected drops, deadline-only changes and ambiguous deadline-spanning drops.
These are recorded events, not a complete reset census; missing ledgers are labelled unavailable.

## Collection and activation (parent only)

No new timer or polling cadence is added. The existing
`model-router-claude-usage.timer` at hourly :23 ET keeps its entry point,
`<danny-skills>/scripts/model-router/refresh-claude-usage.ps1`, and now collects both vendors independently. Codex calls
`account/rateLimits/read` without inference. Claude keeps the existing endpoint or
one-token header request, five-minute cache and failure fallback; no extra Claude poll
is introduced. The JSON result preserves its old fields and adds per-vendor collection
and history status. A failed vendor or failed history write produces exit 1 without
erasing the other vendor's data. The weekly report refreshes through the same readers.

This feature worktree is not activated. After reviewing/landing it, the parent can
collect a baseline on CT202 from the primary checkout:

```bash
cd "/home/danny/Claude/_Claude-Workspace/Skill Creation/danny-skills"
pwsh -NoProfile -File "<danny-skills>/scripts/model-router/refresh-claude-usage.ps1" -Json
```

Smoke: expect both vendor statuses fresh (Claude may be `fresh_or_cache`), history
statuses `recorded` or `no_observation` for an existing Claude cache, and exit 0.
If cached, the next hourly refresh captures Claude. Check the ledger JSON for actual
non-synthetic percentages/deadlines and explicit unknown windows; rerun its read-only
analysis without causing additional inference. Verify the existing timer remains at
:23 ET with `systemctl --user list-timers model-router-claude-usage.timer`; do not
register another timer. There is no schema migration of routing caches.

Required parent schedule-registry delta (not applied by this build): for
`mothership-ai-workspace-ct202-model-router-claude-usage`, update `does` to include
both vendors' durable quota/reset observations; extend `frequency_reason` to explain
that hourly sampling bounds otherwise invisible extra-reset intervals, including when
no model task runs; update `source` to note the no-inference Codex probe alongside the
existing one-token Claude request; include both SQLite state paths in cost accounting.
Keep the cadence/catch-up settings; remeasure p95/CPU/RAM/disk for the extended job and
have the parent reassess its existing 120-second scheduler limit using measurements.
Canonical model-router-operations reference also needs its quota-source description
updated from Codex-session-only to account probe plus retained rollout fallback, and
a pointer here. This build does not edit canonical Resources or schedule-registry.

## Analysis CLI and historical limits

Read-only analysis requires an explicit state root and creates no runtime state:

```bash
cd "/home/danny/Claude/_Claude-Workspace/Skill Creation/danny-skills"
python3 "<danny-skills>/scripts/model-router/quota_history.py" --state-dir "/home/danny/Claude/_Claude-Workspace/Skill Creation/model-router/state" --events --include-archives --format summary
```

Use `--format json` or `--format csv` for export; omit `--events` for quota-window
observations. Human summaries display ET and expected reset times. JSON/CSV retain UTC.
No automatic backfill is run: old reports are sparse and the retained routing snapshots
can have lost window identity or contain synthesized expiry values. History therefore
begins at activation (plus original-timestamp rollout observations encountered naturally).
Past reset causes remain unknown. For a separately verified historical vendor envelope,
`--ingest` accepts one JSON object on stdin with `vendor`, `source`, `observed_at_utc`,
`collected_at_utc`, `provenance: "backfill"`, optional explicit `owner_profile`, and
`data` in the original endpoint shape. It is bounded to that envelope and idempotent;
it cannot rewrite a newer baseline. Do not recursively scan or hash session trees.

## Category exceptions and vendor pins

Jobs keep their `first` and `backup` defaults. Coder and deep-thinker may also carry
`category_overrides.<category>.<slot> = {"model": "…", "vendor": "codex|claude"}`.
Only the named category and slot change; efforts and difficulty tiers come from
the default slot. Each effective first/backup pair must use different vendors.
Old rosters without exceptions remain valid.

Optional `first_vendor_pin` and `backup_vendor_pin` constrain both the default
and every exception on that slot. Coder proposals keep `first_vendor_pin: codex`.
Approval (including `-Jobs`) and publication retain exceptions and pins verbatim.
The distinct-model cap counts job defaults only; exception-only models do not
consume cap space. Proposal reports show both default-only and all-model counts.

`approve-roster.ps1 -Show` lists exceptions and pins. Changing an effective first
clears that job's drift decisions; `-DeclineDrift -Job <job>` declines every model
currently marked for that job and records nothing when no mark exists.
With exceptions, drift uses category-specific backups without proposing a job-wide
swap; the next research pass decides. Bench a category's effective first with
`bench/run-bench.ps1 -Category <category> -Models <challenger>`.

Validation reports `ROSTER_OVERRIDE_JOB`, `ROSTER_OVERRIDE_CATEGORY`,
`ROSTER_OVERRIDE_SHAPE`, `ROSTER_OVERRIDE_FRONTIER`, `ROSTER_OVERRIDE_REDUNDANT`,
`ROSTER_OVERRIDE_VENDOR`, or `ROSTER_VENDOR_PIN` with the affected job/slot/category.
`ROSTER_MODEL_CAP` reports when the distinct job-default models exceed the cap.
See `roster-schema.md` for the exact shape and boundaries.

## Guard override

Applies after a router `wait` in dt-build (moved verbatim from its SKILL.md).

If Danny then approves going past the cap (any wording, e.g. "bypass the cap", "use the router anyway"), run `pwsh -NoProfile -File "<danny-skills>/scripts/model-router/guard-override.ps1" -Vendor codex,claude -Reason "<his words, time ET>"` once and re-resolve: it lifts the guard to 100% host-wide for every director, coordinator and builder until the weekly reset; a real limit refusal still blocks. Never grant it without his approval in this conversation.
