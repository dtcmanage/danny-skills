# Managed resume bootstrap measurement (October 11, 2026)

## Lean coordinator entry (November 24, 2026)

The long-run repair accepts every exact roadmap ID mentioned in a free-text
`current_milestone`, including multiple concurrent milestones. Unknown IDs fail
with a concrete replacement line. Multipart reads serve one content-addressed
temporary snapshot; each part checks live identity, runnable state, the checkpoint
(excluding auto-maintained `status_line`) and all pinned source hashes. Changed
authority or next-action state still fails closed. `status_line` is also excluded
from the authority checkpoint hash for newly built manifests.

Approvals and standing operator notes appear once, as complete mandatory originals.
The current view adds live jobs and the latest five events. Evidence-note and
recovery history remains available through `-Section history`, with event/job
files named for further reads. Plain artifact locator fields in generated
`build-plan.md` and `build-state.md` are navigation; explicit scope references and
full-read instructions still require the entire original. Verified old manifests
migrate only with unchanged pinned source bytes; stale authority requires the
existing full-read recovery.

The budget fixture now includes synthetic history sized from the trusted-devices
run: 38 completed jobs, 156 events, 35,008 roadmap characters, 15,000 acceptance
characters, 19,000 decision-log characters, 5,335 standing-note characters and
2,380 approval characters. Mandatory approval/note history is retained; evidence
history and implementation prose are deferred. The fixture also retains its large
mandatory-plan stress case, and every numbered part counts against the reserve.

The coordinator bootstrap now reads the generated system instructions, the bounded
entry, the state digest, then marks bootstrap. `read-coordinator-rulebook.ps1`
defaults to `-Section entry`; its named sections retain execution, adapter,
routing, worker-brief, checkpoint and recovery rules for their action triggers.
The entry retains the complete authority-read contract and deterministic policy,
plus bootstrap path conventions and the always-visible approval-stop wait rule.
Full shared conventions load before authoring.
Canonical git/model-routing/build-process references load before actual git work,
dispatch, or new-build/close-out work respectively; reading existing state does
not preload them.

The ae9da31 rendered entry measured **57,045 characters / 12,710 o200k_base
tokens**. The revised entry measures **17,805 characters / 3,684 tokens**,
below its enforced **20,000-character** ceiling (tool display ceiling: 30,000).
The budget fixture is **16,334 / 20,000 tokens**, including a 10,000-token state
and mandatory-original reserve, 2,500 for tool/reasoning/fallback overhead and
150 for the bridge. The previous plan was 18,860 / 24,000 with only a 6,000-token
state reserve. The state reserve is now checked against actual isolated fixture
output, including the read plan and every numbered part: **26,954 characters /
5,846 tokens** in the integration-fix run. Temporary locator lengths can slightly change
the fixture count. Any state output above its reserve fails the budget test.
These proxy plans are distinct from actual model measurements.

Replayed onto dt-build 2.60.0's coordinator waiting behavior, the trimmed entry
had omitted the stop rule. Restoring it adds 538 characters / 127 tokens while
keeping all other entry reads unchanged. Stops use `await-danny -WaitMinutes 7.5
-CallStartedUtc ...` with tool timeout `600000`; approval continues in the same
coordinator, every other result checkpoints and ends. The blocking-approval
fixture's prior failure was its two rendered-rulebook assertions; its 67 process
checks passed, including same-PID continuation and the watcher/lease behavior.

`read-coordinator-state.ps1` verifies registration, watcher lease and runnable
state, emits the complete checkpoint/approvals/notes, a compact run identity and
job/event view (complete record and JSON on disk at printed paths; `-Full` prints
them inline), exact current milestone rows, verified authority index and every
mandatory original. Legacy
artifact locators (`roadmap_path`, `design_path`, `plan_path`) stay pinned and
indexed without being mistaken for the newest stop boundary. Lifecycle plans,
inherited artifacts, boundary references and explicit full-read directives remain
mandatory; action-time full reads are
unchanged. Existing manifests migrate only after full legacy verification, with
identical source hashes/coverage and checkpoint authority; changed sources fail
closed. A closed boundary naming an artifact outside its enumerated set also
fails, requiring corrected enumeration or complete full-read fallback.
Current milestone IDs match the roadmap's first column exactly; missing,
duplicate or ambiguous rows fail the read. Lifecycle records, checkpoint and
roadmap are rechecked after collection. Large legitimate authority sets use
numbered output parts requiring `-ExpectSha` from the initial plan; a changed
snapshot fails with no partial output and requires restarting the complete read;
no source is clipped to meet a token target.
Every part rechecks the live managed registration, watcher lease and runnable
state, and rediscovers authority paths against the pinned manifest, including
previously absent known files. Approvals, standing notes and context-wall state
are included before the marker regardless of mandatory-path selection. The final
part appends a freshly read jobs/events view that supersedes the snapshot's
evidence; read it before marking bootstrap. Snapshots live in a per-user 0700
directory and are deleted when the final part is served.

Before the independent review fixes, a live Opus 5.5 probe using the launcher's lean flags and tools, against an isolated
copy of the real phone-look run, measured **20,164 first-turn tokens, 35,333 at
bootstrap, and 15,169 coordinator-added tokens**. The only pre-marker commands
were entry and state digest, followed by the marker; no jobs were dispatched.
The final probe also exercised migration from a fully pinned legacy manifest;
the copied job-event ledger SHA-256 stayed unchanged.
The first exploratory probe measured 24,906 added tokens and exposed the design
artifact fallback; that repair is included. All evidence and per-section counts
are retained in the feature worktree's `.dt-build/lean-entry/` directory. That
15,169-token result is historical, not a new live measurement of the review fixes.
Round 2 remeasures generated entry and full fixture state without launching a
nested model agent, as required by the fix-round instructions.

This is a bootstrap-only probe, not a claim that every run fits 20,000 tokens.
Explicitly required large originals still load, even when they exceed the target.
The runtime marker's existing 50,000-token alert remains unchanged; the tightened
20,000-token fixture and explicit observed-transcript check enforce this change.

## Lean workers and single-entry resume (November 24, 2026, 8:00 AM ET)

The live headless comparison ran from the `danny-skills-lean-workers` worktree using
the current Claude mechanical roster model, `claude-haiku-4-5-20251001`, low effort,
identical six-tool lists and strict MCP configuration. JSON `usage.input_tokens +
cache_creation_input_tokens + cache_read_input_tokens` fell from **34,882 to 21,635**
for the same one-turn rule question: **13,247 fewer tokens (38.0%)**. Both answers
correctly named US Eastern and Skill Creation from the loaded rules. A separate
lean launch exercised Bash, Read, Edit, Write, Glob and Grep with no permission
denials. Actual wrapper launches in full/lean modes also passed the same question.
The saved login was used without an OAuth environment variable. These are worker
measurements; different projects and models have different startup costs.

Historical coordinator `a5b936f6-8700-4a1c-8e52-ee984843119c` measures **99,290 baseline,
56,441 host overhead and 42,849 coordinator-added tokens** with
`<skill>/scripts/measure-resume-bootstrap.py --transcript <transcript> --diagnostic`.
This resolves the observer's rounded 43–47k estimate against the actual marker.

The old source read plan measures **40,262** including an 18,000 native-runtime
reserve: **22,262 coordinator-added** after removing that same reserve. The revised
fixture measures **18,497 coordinator-added**: **3,765 fewer (16.9%)** on the same
source-token basis. It includes a 12,347-token rendered entry, the unchanged
6,000-token authorization reserve and 150-token bridge reserve. The new **24,000**
read-plan assertion leaves 5,503 tokens (29.8%) of margin. Host overhead is now
explicitly excluded from this fixture; it is still separately measured on live
transcripts, and the runtime marker's existing 50,000-added-token alert is unchanged.

The launcher reads only the rulebook command first. The renderer emits selected
resume sections and shared policies once, keeping the complete authority-read
contract verbatim and deferring checkpoint-writing, launch-watch and rollover
procedures until needed. State JSON is compact without dropping approvals or notes.
Managed resumes prefer the existing verified digest even for small sets, while
every mandatory current original and action-time full read remains required.
This avoids preloading roadmap implementation text and replaying persisted output.
The 18,497 count is a reproducible read-plan estimate, **not a new live coordinator
baseline**; the next actual managed resume must still be measured. No live run
artifacts were changed for this task.

Regression coverage checks worker instructions and ProjectPath, tools by job type,
skills disabled, option termination, full-context opt-out, inherited-environment
fallback, deterministic generation, complete authority coverage under digest
preference, one-line verified state, and the single-entry budget.

## Lean bridge follow-up (October 11, 2026)

Measured before implementation against the recent 1:32 AM ET coordinator log
`coordinator-mc-20261011053212-94f5c9.log` and its referenced rollout. Its successful
marker was **84,948 actual input tokens**. Twelve executed required-chain reads
(four files read three times) emitted **32,393 o200k_base text tokens**. Scoped
memory and build-process emitted another 4,210 and 1,137. These command-output
counts include observed encoding/tool output; they are not isolated source counts.
The source-only canonical parent/scoped resume reads sum to **16,367 tokens**.
Native root CLAUDE.md remains loaded and is included in the runtime reserve.

The post-cap-fix read-plan simulation before this change was **45,339 tokens**.
The lean simulation is **32,864**, a **12,475-token (27.5%)** reduction. Both retain
the same 18,000-token runtime/native reserve and 6,000-token authorization reserve.
Lean removes eager canonical reads and build-process, replaces the separate adapter
read with a 5,523-token rendered rulebook (adapter plus current Model routing,
Context discipline, milestone execution and Guardrails sections), updates the resume
guide, and adds a conservative 150-token hook reserve. The actual lean manifest
is **118 tokens**. Shared deterministic/conventions reads remain.

`tests/fixtures/lean-bootstrap-comparison.json` records both complete component
inventories. Reproduce the after simulation with `<skill>/scripts/measure-resume-bootstrap.py
--manifest <skill>/scripts/tests/fixtures/resume-bootstrap-budget.json --repo-root <repo>`.
The renderer reads authoritative sections instead of maintaining a copied policy.
The bridge's golden fixture proves ordinary output is byte-identical; jobs and both
chunk wrappers strip the coordinator-only variable. Authority checks remain before
mark-bootstrap; existing registration and all approval/boundary sources still control.

This is a simulated text-read budget, not a new live coordinator measurement. No
coordinator was launched against core-durability-20260922 and no run file was edited.
Native instruction discovery, tools, model behavior and the size of actual boundary
records can change the eventual live baseline. Compare its next successful marker
before claiming a measured live reduction.

### Final merged-baseline remeasurement

Main advanced to d2264cb during verification. Preserve its 45/30-minute chunk
limits and release this change as dt-build 2.21.15 / plugin 0.24.3. Remeasuring
main's ordinary plan against current canonical files gives **45,416 tokens**;
the rebased lean plan gives **32,928**, a **12,488-token (27.5%)** reduction.
The rendered rulebook is now **5,587 tokens**. Relative to the initial pair,
upstream 06afc76 added 64 tokens of adapter guidance to both sides. A concurrent
File Sorter MEMORY.md update added 13 tokens to the ordinary plan only; lean
never reads that scoped memory during bootstrap. Canonical parent/scoped reads
now total 16,380. This task made neither concurrent change and edited no run files.
Both reserves remain unchanged. The comparison fixture retains the initial pair
as well as this final pair so every count delta is attributable.

Read-only audit of core-durability-20260922. No live run file was changed. All times below are US Eastern.

The 10:54 PM October 10 coordinator marked **92,544 actual input tokens**. The 1:02 AM October 11 coordinator marked **109,770**. These are actual model counts from successful mark-bootstrap outputs. The table attributes executed command output text with the reproducible o200k_base tokenizer; it is a proxy, not a reconciliation of runtime/tool framing or internal model tokenization.

| Read/output source | 10:54 PM text tokens | 1:02 AM text tokens |
| :-- | --: | --: |
| MEMORY.md | 16,432 | 10,831 |
| CLAUDE.md | 11,210 | 7,512 |
| OneDrive Migration/CLAUDE.md | 2,118 | 1,449 |
| OneDrive Migration/File Sorter/CLAUDE.md | 2,874 | 1,953 |
| 00_Resources/build-process.md | 1,137 | 2,274 |
| installed/dt-build/SKILL.md | 7,951 | 15,902 |
| OneDrive Migration/File Sorter/MEMORY.md | 4,265 | 0 |
| OneDrive Migration/File Sorter/db-durability-refresh/CONTEXT.md | 796 | 0 |
| Other commands, evidence, run records, reconcile/status and discovery | 420 | 10,065 |
| installed/dt-build/references/adapter-codex.md | 1,775 | 1,775 |
| installed/references/conventions.md | 72 | 0 |
| installed/references/deterministic-reference-policy.md | 75 | 0 |
| OneDrive Migration/File Sorter/db-durability-refresh/design/_build-state.md | 4,180 | 2,048 |
| Skill Creation/danny-skills/references/deterministic-reference-policy.md | 407 | 407 |
| Skill Creation/danny-skills/references/conventions.md | 1,607 | 1,607 |
| 00_Resources/model-routing.md | 2,800 | 2,909 |
| 00_Resources/git-workflow.md | 4,191 | 8,382 |
| 00_Resources/ops-conventions.md | 1,786 | 1,998 |
| 00_Resources/codex-cli-usage.md | 8,106 | 0 |
| Skill Creation/danny-skills/skills/dt-build/scripts/dt-job.ps1 | 1,296 | 2,487 |
| File Sorter/MEMORY.md + project CONTEXT.md | 0 | 4,608 |
| Skill Creation/danny-skills/references/html-artifact-policy.md | 0 | 607 |
| Tech-stack (125 lines) + acceptance + codex-cli-usage | 0 | 10,159 |
| installed/dt-build/references/acceptance-contract.md | 0 | 3,042 |
| 00_Resources/workspace-sync.md | 0 | 2,629 |

Rows with combined shell reads include all output from that command. In particular, the 1:02 AM combined tech-stack row includes its first 125 lines, acceptance-contract and codex-cli-usage. The scoped memory row includes CONTEXT.md. Repeated reads are counted each time; root CLAUDE.md was native and is included in runtime context rather than command output.

Before bootstrap, the first coordinator read required parent files **three times**, and codex-cli-usage **twice**. The second read parent files twice, the entire dt-build skill twice, build-process twice, git-workflow twice, plus acceptance, routing, sync, checkpoint, evidence and discovery. A failed evidence read delayed the successful marker. Additional tech-stack and session-audit skill reads after the marker then exhausted the hard margin without a job dispatch.

## Individual current file contributions

These are October 11 source-text measurements, excluding tool framing. This inventory includes the files that combined historical shell reads cannot split exactly.

| File | o200k_base tokens | Resume timing |
| :-- | --: | :-- |
| CLAUDE.md | 6,054 | native; do not reread |
| MEMORY.md | 5,340 | required |
| _Claude-Workspace/CLAUDE.md | 3,696 | required |
| _Claude-Workspace/OneDrive Migration/CLAUDE.md | 668 | required |
| _Claude-Workspace/OneDrive Migration/File Sorter/CLAUDE.md | 920 | required |
| _Claude-Workspace/OneDrive Migration/File Sorter/MEMORY.md | 4,209 | scoped current state |
| _Claude-Workspace/OneDrive Migration/File Sorter/db-durability-refresh/CONTEXT.md | 398 | scoped terminology |
| _Claude-Workspace/TCM Tech Stack Reference.md | 43,285 | when implementation step is triggered |
| _Claude-Workspace/00_Resources/git-workflow.md | 4,190 | before git action |
| _Claude-Workspace/00_Resources/model-routing.md | 2,900 | before dispatch |
| _Claude-Workspace/00_Resources/build-process.md | 1,136 | before marker |
| _Claude-Workspace/00_Resources/ops-conventions.md | 1,993 | when launcher/alert step is triggered |
| _Claude-Workspace/00_Resources/codex-cli-usage.md | 4,052 | before invoking/configuring Codex |
| _Claude-Workspace/00_Resources/workspace-sync.md | 2,621 | at actual sync step |
| skills/dt-build/references/acceptance-contract.md | 3,041 | before acceptance gate |
| skills/dt-build/SKILL.md | 8,161 | current execution sections after marker |
| skills/dt-session-audit/SKILL.md | 3,840 | at actual close-out |
| run/build-state.md | 288 | before marker |
| run/build-plan.md | 265 | before marker |
| run/approvals.json | 59 | before marker |
| run/reference-manifest.md | 321 | when current milestone needs frozen contract data; never also reread source |
| run/reference-pack-contracts.md | 2,271 | when current milestone needs frozen contract data; never also reread source |
| run/reference-pack-glossary.md | 790 | when current milestone needs frozen contract data; never also reread source |
| _build-state.md (current live file, read only) | 2,096 | before marker; lean writer bounds future rewrites at 8 KiB |

## Budget and regression gate

The representative Codex-pinned resume budget is **45,339 text tokens**, including an 18,000-token reserve for native/runtime/tool context and 6,000 for checkpoint, run records, complete approvals and operative boundary sources. The native/runtime reserve is calibrated from the first 1:02 AM input (28,397) minus its initial required-read output proxy (11,097): 17,300, rounded up. The safety reserve cannot be satisfied by omitting an authorization read. FS-64 allows the verified mechanical authority digest above 32,000 authority characters (approximately 8,000 text tokens), or after a context wall. Current boundary and complete approvals remain full bootstrap reads; inherited originals move to full reads immediately before governed actions. This replaces the previous all-originals-before-marker rule without changing authorization. The 32,000-character value is a soft target: above it, proceed with all current authority and a visible `over_target` warning in verification JSON and the Markdown header. The manifest pins the 32,000 target and a 128,000-character hard ceiling (approximately 32,000 text tokens); only above the ceiling does `AUTHORITY_BOOTSTRAP_BUDGET` stop the coordinator, suggesting operator consolidation or supersession of old stop records. Exactly either threshold is accepted. Over-target bootstraps must be confirmed by the observed-transcript check on the next resume. Actual tokenizer/marker checks remain required; character sizing is a read-plan guard, not a token guarantee.

The versioned read-plan fixture retains source counts/hashes. Regression tests remeasure current repo files and, on this workstation, current canonical files. At 50,000 or above the budget check fails. A separate observed-transcript check gates coordinator-added tokens as described below. Historical full-baseline counts above remain unchanged. Install <skill>/scripts/requirements-bootstrap.txt for the pinned tokenizer.

**Limitation:** 45,339 is a measured read-plan budget, not proof of a newly launched coordinator baseline. No new coordinator was launched against the live run. Runtime overhead, oversized existing boundary documents or a model disregarding the entry contract can raise actual context. The observed-transcript check must be run on the next actual resume before claiming its coordinator additions are below 50,000.

Example diagnostic: `python "<skill>/scripts/measure-resume-bootstrap.py" --transcript <rollout.jsonl>`; exit 1 means coordinator-added tokens reached or exceeded the target. Add `--diagnostic` only for historical reporting. The watcher still counts a rotation with no new job events as thrash, regardless of its marker size.

## Historical ledger replay

A read-only replay of the original launch/event rows recognizes all five continuations after the first launch as productive predecessors. The 11:08 PM successor was triggered by a detached job completion just after the 11:07 PM rotation request; progress credit must follow the predecessor's continuation, even when the launch trigger is a newer terminal event. The regression proof covers this ordering. The three coordinators starting at 12:58 AM, 1:02 AM and 1:06 AM recorded no new job events before their rotations and remain thrash. The new cap pauses after six counted launches, rather than after six total launches.

Legacy continuation rows without requested_by/consumed_event_seq use episode timestamps and the run's current consumed cursor. New continuation rows snapshot the cursor under the run lock and name the requester, so later consumption cannot turn an unconsumed-trigger episode into a productive one. A legacy ledger cannot retroactively prove the exact cursor at continuation time; this compatibility fallback is explicit.

Token counts normalize CRLF to LF consistently. The earlier 45,360 budget fell by 21 tokens after normalization: root MEMORY.md contributed 19 fewer and workspace CLAUDE.md 2 fewer; no canonical file content was changed by this fix.

## Host overhead and coordinator additions

`mark-bootstrap` retains `baseline_tokens` as the full context; context-guard soft/hard limits still use it. `host_overhead_tokens` is the first assistant request's input + cache-read + cache-creation tokens on Claude, or the first token_count event's last input_tokens on Codex. `coordinator_added_tokens = baseline_tokens - host_overhead_tokens` is judged against the 50,000 target (exactly 50,000 fails). The marker and observed-transcript report include all three values and the target result. Missing first-turn usage falls back to the full baseline and explicitly reports host overhead unavailable. The Claude capture hook refreshes the split when it corrects transcript identity.

`python "<skill>/scripts/measure-resume-bootstrap.py" --transcript <transcript.jsonl>` accepts Claude Code assistant tool_use/user tool_result records and Codex rollouts, including CommandExecution events and paired tool calls/results. Only an executed successful marker counts. The read-plan simulation remains a separate conservative estimate; its runtime reserve is not a measured host overhead.

## Transcript discovery for mark-bootstrap

Moved from the host adapters (2026-11-23) to keep them under their word cap; the behaviour is unchanged.

- **Claude Code:** without `-TranscriptPath`, the context guard resolves `CLAUDE_CODE_SESSION_ID` under `CLAUDE_CONFIG_DIR/projects`, preferring the cwd project folder and excluding subagents; missing ids or files use the existing cwd discovery (`transcript_discovery: cwd-fallback`).
- **Codex:** without `-TranscriptPath`, the context guard matches `CODEX_THREAD_ID` against rollout `session_meta.id` under `CODEX_HOME/sessions`; missing ids or files fall back to cwd discovery (`transcript_discovery: cwd-fallback`).
- On both hosts the watcher keeps matching a coordinator's launch prompt to find its transcript.
