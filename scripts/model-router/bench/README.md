# Internal benchmark task bank and golden review

`generate-fixtures.py --output <temporary-folder>` reproduces seeded synthetic
fixtures without changing the bank. Retained legacy task fixtures and harness
support are copied from the bank; tests independently pin original source hashes.
The obsolete canary runner is removed; historical outcomes remain readable.

Python grader dependencies are pinned in `requirements-grading.txt`. The React
render harness owns `tasks/ui-frontend-card/harness/package.json` and its lockfile.
Provision these controlled dependencies outside candidate execution. The grader
never executes a candidate's install or download instructions. React renders in
JSDOM; Tailwind utilities are compiled and DOM selection/preservation are asserted.
This checks behavior and computed layout rules, not pixel appearance in Chromium.

CT202 (ai-workspace, Linux) owns benchmark/research execution, approvals and reporting;
Windows and Mac are read-only observers of the published roster.

The spare-window gauntlet uses only Claude and Codex judges, excluding the answering
vendor. Claude and Codex rubric answers therefore carry `single_judge: true` in
grades, per-call judge records and ranking rows. Google contenders run only automatic
graders until an allowance reader exists. Calibration is suspended because anchors
would require own-vendor judging; gauntlet grades remain advisory by design.
On resume, saved judgments adopt this panel and already-satisfied results are graded
without another call. Completed anchors and unsupported Google rubric work are removed
from both saved judgments and their queue entries. Historical comparison-ledger
two-judge rules below apply to comparisons, not gauntlet pass/fail ranking rows.

Quota guard refusals halt the comparison with `status: deferred` in the bench ledger,
including the blocked vendor and `resume_after_utc`. If no reset is known, that time
is a one-hour recheck (`resume_after_source: recheck`), not permission to bypass the guard.
Calls already in flight may finish; queued calls stop and blocked calls create no outcomes.

For read-only historical analysis, run `python scripts/model-router/bench/bench_outcomes.py
--state <router-state> --quota-blocked` to emit JSONL line numbers and complete rows matching
the old environment / `quota blocked` pattern. `--summary` instead reports pass/fail-only
rates by job, tier, model and effort. Unknown and ungraded rows are excluded from those
denominators; an all-unknown group has a null rate. Neither command edits history.
Comparative verdicts remain conservative: unresolved unknowns prevent a decision or proposal.

Research, eligible new-model detection and observed performance drift automatically request comparisons. Benchmark execution generates the golden-review page and pending state. The weekly report surfaces pending approval. To review the owner's bank, use its permanent router bench state:

```bash
cd "/home/danny/Claude/_Claude-Workspace/Skill Creation/danny-skills"
python3 scripts/model-router/bench/review.py --state "/home/danny/Claude/_Claude-Workspace/Skill Creation/model-router/state/bench" --port 0
```

Open the printed `http://127.0.0.1:<port>` URL to save choices. The generated HTML
is also suitable for a read-only preview; its controls require the running server.
`--generate-only` writes a preview and pending state without opening a server.
State layout is `golden-approval.json` and `review/<date>-golden-review.html` under
the supplied folder. For synthetic validation, supply a temporary state folder instead. Only Danny approves the answers and rubrics.

All tasks must be approved for overall approval. Needs-change survives restarts.
Any bank byte/path change resets choices, regenerates HTML, and rejects stale
forms. SHA256 includes relative names and bytes of the entire task bank, including
support code and dependency lockfile; installed dependencies and Python caches
are excluded. Framework metadata remains provisional. The server binds only
127.0.0.1, rejects reserved ports and foreign Host/Origin, and uses a session CSRF
token. It sends no alerts and changes no runner, trigger, roster, or live state.

## Release test counts

On CT202, run the router Python suite with the standard build-test interpreter
(`/home/danny/.local/share/build-test-venv/bin/python`), which supplies pytest,
FastAPI, Pydantic and HTTPX. The nightly workspace interpreter is provisioned
separately; use the build-test interpreter to match the release gate. Install the
locked UI harness dependencies in each worktree;
do not link another checkout's `node_modules`.

```bash
cd "/home/danny/Claude/_Claude-Workspace/Skill Creation/danny-skills"
npm ci --prefix scripts/model-router/bench/tasks/ui-frontend-card/harness --no-audit --no-fund
```

```bash
cd "/home/danny/Claude/_Claude-Workspace/Skill Creation/danny-skills"
/home/danny/.local/share/build-test-venv/bin/python -m pytest scripts/model-router/tests -n 4 --dist loadfile -q
```

Substitute the isolated worktree path in both commands when testing a feature.
The release gate resolves this interpreter through `scripts/lib/resolve-test-python.ps1`.

The combined Windows gate declares 23 suites: the previous 20 plus cache-duration,
judge-effort and proposal-validity regressions. Read the generated evidence for the
actual pass/fail result; declared suites alone do not establish acceptance.

Each PowerShell benchmark suite increments its counter only after an existing
`Assert` succeeds, including checks inside loops and injected callbacks. The runner
captures both fresh refusal children, requires exactly one positive numeric summary
with zero failures from each, and adds those measured counts to its own checks.
Child output is prefixed so only the parent's final `SUMMARY` is authoritative.
A nonzero child exit, missing/empty summary, duplicate summary or invalid count
fails the parent. No count is inferred from scenario labels or assertion source lines.

Transport recovery: `turn/moderationMetadata` is accepted only with typed thread/turn
IDs bound to the active turn. Its raw metadata is discarded before event buffering.
Unknown methods and uncaptured warnings fail closed. Diagnostics retain at most eight
shape records with fixed field names, types and bounded lengths/hashes, never raw text
or metadata. The previously captured disabled-host warning remains the only warning
accepted; this repair adds no warning shape.

The disabled code-mode host still declares custom `functions.exec` and function
`functions.wait`. No tools means none usable; these two declarations are accepted
only after verified controls and the captured disabled-host warning for the same
turn. Tool invocation attempts remain forbidden. The final raw message may carry
`status: completed` and empty `annotations` and `logprobs`; other values fail closed.
Raw-evidence failures retain a fixed reason (`raw_item_invalid:<fixed type or
OTHER>`, `response_count`, `answer_mismatch`, or `protocol_shape`). Rejected raw
items also retain schema type/key names and hashes of unfamiliar names, never
item values or text. Processing stops at 128 rejected shapes instead of dropping
additional diagnostics.

Codex 0.171 retries dropped streams inside the same turn. A matching
`error` with `willRetry:true` abandons the current inference evidence; up to five
such notifications are accepted (the default OpenAI provider retry limit).
Unknown raw types in the accepted attempt still fail, and tool calls, reroutes,
malformed event envelopes and reused response IDs remain forbidden across retries.
The final attempt requires exactly one valid response with matching final text
and usage. After retry, latest-response usage (`last`) is checked separately from
thread totals. Aggregate usage preserves observed abandoned spend;
`abandoned_usage` reports its observed difference from final-response usage.
An abandoned attempt without complete usage observations sets `usage_partial`
and `abandoned_usage_partial`; observed zeros alongside these flags do not prove
zero spend. Old transports without `last` use the prior observed usage baseline.
Hidden retry notifications do not authorize discarding evidence. The historical
`OTHER` item type remains unproven until safe shape evidence identifies it.

Codex's cache-preserving effort control has exactly this shape:
`{"type":"configuration_update","reasoning":{"effort":"high"}}`.
The transport accepts it once after the completed user-message event, before any
stream retry and before inference finishes,
only when the outer keys are exactly `type, reasoning`, the nested key is exactly
`effort`, and the value equals the requested effort. It never counts as a response.
Changed effort invalidates the comparison with reason `effort_reasserted_mismatch`;
extra fields, duplicate controls, stale IDs and unsupported timing remain forbidden.
Source: Codex `rust-v0.171.0`, `protocol/src/models/configuration_update.rs` and
`core/src/session/reasoning_effort.rs` (paths relative to `codex-rs/`). The control
can affect backend effort, so it is not accepted as an arbitrary informational item.

Unknown-gate alerts distinguish fully scored split judges from execution failures.
A completed comparison whose judges split and establish no wins is called
inconclusive; unknown answers, grader failures and dispatch failures retain
"could not run" with the dominant recorded cause. The existing `bench-unknown`
deduplication identity is unchanged. These messages do not change the judging rules.

Every real comparison generates the installed app-server JSON schema before any model
call, writes `bench/protocol-schema.json`, and includes new methods in its report.
If schema discovery fails, the comparison records `unavailable` with a fixed reason and continues; the protocol smoke saves that reason and exits nonzero before any model call.
New methods are evidence, not authorization to accept them. Six structural failures
across signatures with no successful Codex completion halt all queued calls through
the shared spend guard; in-flight calls may finish. Structural failures have no retry;
timeouts retain the old retry rule. Completed tiers are retained but cannot qualify
proposals after a comparison halt. Halt alerts use the existing signature dedupe;
read-only ledger reporting never sends alerts.

Ranked quality is unknown without at least three jointly scored rounds. Missing answers
and unavailable judges cannot establish a tie. The ledger reader displays historical
unscored sides as unknown without rewriting saved rows or validating old tie approvals.

For coder and deep-thinker, top-level `tied` means **all routable tiers** tied
(standard and hard when present; beyond never counts). It can be false while
`tiers[standard].tied` is true. The combined result's qualification flags are
always false: approval proposals come from each tier's `tie_qualified`, which
also requires sufficient ranked-quality evidence when ranked tasks apply.
`save_tie_proposal` additionally checks shadow mode and the approved roster's
model and effort pair, and records the bank identity for approval revalidation.
Approve the pending tier proposal with `approve-roster.ps1 -ApproveTie -Job ... -Difficulty standard|hard`;
the combined `tied` field never authorizes approval.

A coordinator may run one tiny transport probe with
`pwsh -NoProfile -File scripts/model-router/bench/smoke-transport.ps1 -Vendor codex -Model <non-frontier-model> -Live -OutDir <temporary-folder>`
(or `-Vendor claude` with a Claude model). Omitting `-Model` uses the configured fast
slot for that vendor and its effort. It uses the benchmark Codex transport or
the existing Claude `--safe-mode` launch. Without `-Live` it refuses before any call.
Each event is marked `seen` or `not-exercised`; success proves only exercised paths.
The sanitized report contains no raw model output, metadata or warning text. A warning
shape can be approved only in a follow-up after coordinator evidence; no smoke result
changes an allowlist automatically.
Any status other than `ok` exits nonzero. Reports preserve the failure category,
fixed detail and bounded reason. Job commands ending in `exit $LASTEXITCODE` preserve
the child exit code; an unknown smoke report is a failure.

## Codex structural failures

All Codex comparison failures use `codex_appserver.classify_failure` before
counting or retrying, including wrapper crashes, invalid output and engine
dispatch exceptions. Six structural failures across signatures with zero Codex
completions halt the comparison; structural reps are never retried. Transport
timeouts retain the old retry rule. Real identity changes and quota refusals
retain their named invalidation/deferral rules; missing identity fields are
structural. Auth failures use `auth:account` or `auth:unauthorized` and tell the
operator to re-authenticate. API-key auth remains rejected.

Final `codex error: serverOverloaded` and stream-drop errors are structural.
An outage halts cheaply at six and can be rerun; one such event after a success
leaves that rep unknown without retry. Claude retry behavior is unchanged.

## Freeze a bank during golden review

`review.py` takes an explicit **bench** state folder (`<router-state>/bench`),
and optional `--tasks` for the public candidate bank. Private inputs resolve beside
the router state as usual. Freeze only with the expected **full** raw bank hash:

```bash
python scripts/model-router/bench/review.py --state <router-state>/bench --bank-freeze freeze --expected-hash <64-character-sha256> --reason "Preserve Danny's review"
python scripts/model-router/bench/review.py --state <router-state>/bench --bank-freeze check
python scripts/model-router/bench/review.py --state <router-state>/bench --bank-freeze unfreeze --confirm-unfreeze --reason "Deliberately revise bank"
```

`bank-freeze.json` schema 1 records `task_bank_sha256`, `files` (relative POSIX
path to SHA256; private names have `private/` prefix), `reason`, and ISO `date`.
The raw bank hash algorithm is unchanged. During incomplete review, changed or
unreadable inputs refuse before updating approval, hash, or review artifacts.
Corrupt markers also refuse; deliberate unfreeze can remove one for recovery.
The freeze stops enforcing when the pinned hash has `approved: true` and every
pinned task's choice is approved. The marker remains until explicit unfreeze.
There is no automatic unfreeze. Without a marker, bank edits retain the existing
behavior of resetting all choices to pending.

Start the review with `python scripts/model-router/bench/review.py --state
<router-state>/bench` and open the exact `http://127.0.0.1:<allocated-port>` printed
by the running server. The default port is 0 (allocated by the OS). Inspect all
55 tasks in the live bank; Approve/Needs change saves automatically, and all
approved permits non-shadow benchmarking. Generated HTML is a disabled static
preview and cannot save choices.

The always-run `bench-bank-freeze` release gate checks **candidate checkout**
public tasks against the marker in `Get-RouterStatePath` (honoring
`DT_MODEL_ROUTER_STATE`); it performs no writes and succeeds on clones without a
marker. Python bench execution still requires explicit state and never selects
live state implicitly.

Gauntlet plans require `--approval <golden-approval.json>` and accept `--tasks`
and `--private` bank roots; only exact-version approved tasks dispatch.
Community import CLI requires `--output`; the Python API defaults to
`~/.cache/model-router/bench/community-scores.json`.
Transcript mining accepts `BENCH_REDACT_NAMES_FILE`, a private UTF-8 file with
one person, LP, or counterparty name per line. Matching is literal, case insensitive,
and bounded by word boundaries. Missing configured files fail closed. No generic
capitalized-word heuristic is used because task titles and technical terms collide.
