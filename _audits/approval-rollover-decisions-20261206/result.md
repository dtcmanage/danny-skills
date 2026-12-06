# Approval rollover decisions — dt-build 2.74.0

Branch: feat/approval-rollover-decisions. Base main: 043f1c04d1d14037f5deef7dc33a692a8732251f. Implementation/release through 2a6d694; later audit commits retain verification evidence. Plugin 1.4.36. No push, merge, live-run write, model review, installation, Command Center modification or session-closing action was performed.

The existing ledger/compose/single-independent-review/verify/install pipeline now permits evidence-backed decisions for archived approval clauses and clauses inherited from earlier approval rollovers. A stack can prune an existing record with no newly eligible receipts. Stacked and consumed-open-milestone clauses default to carry. Worker-drafted keyed decisions are applied atomically by `-Action decide`; a consolidation id can be explicit or inferred from a unique replacement entry. Unknown ids and unsupported decisions/evidence refuse the batch.

Fresh immutable receipt provenance determines every clause's milestone scopes across rollovers. An unaccepted or unknown milestone's clause requires a carried superseding clause or a covering consolidation. The keyword/class guard refuses discarding protected holds/restrictions, including posting, issuance, mail, source collection, job activation, autoapprove, VM290, 10903/10937 and November watermark authority. Semantic supersession and strictest-wins consolidation still require independent review: every drop stale, every consolidation covers, archive verdict safe, exact prompt/output provenance. Preview remains non-installable without that review.

## Dry run

Copy: `/home/danny/.cache/e043b506/runcopy3` (created with cp -a from the specified read-only live run). The exact operator script was executed through prepare/decide/compose/preview on this copy. Approval and checkpoint hashes remained unchanged.

| Measurement | Characters |
| --- | ---: |
| Copied source with its previous authority pointer | 93,949 |
| New all-carry candidate, same snapshot | 93,933 |
| Draft consolidation candidate | **69,959** |
| Reduction from all-carry candidate | **23,974** |
| Draft authority record alone | 9,373 |

The all-carry candidate's 16-character difference from the source comes from the shorter rollover name: 4 fewer characters in the authority record, 4 in the approvals pointer, and 8 in the mechanical index. The consolidation replaces 33 original clauses with one 8,422-character restatement; record size falls from 33,347 to 9,373, exactly the 23,974-character bootstrap reduction. Other mandatory reads remain present. The brief's 93,864 was the earlier installed preview; these results use a fresh copy and freshly generated index, with explicit component counts in source-measurement.json rather than treating that prior number as current.

No newly eligible receipt was archived in this dry run: this is a pruning-only stack. The draft expires accepted M01-M05 one-shot execution allowances while preserving continuing product rules, scoped restrictions, M06 conditions and holds. Its semantic coverage has **not** been independently reviewed. The preview reports review_required:true and installable:false. No review provenance was fabricated. The live operator must obtain the existing high-effort independent review before verify/install, and any newer clauses remain carried by default.

## Commands and drafts

Exact commands: `/home/danny/Claude/_Claude-Workspace/Skill Creation/danny-skills-approval-rollover-decisions/_audits/approval-rollover-decisions-20261206/operator-commands.md`.

Operator script: `/home/danny/Claude/_Claude-Workspace/Skill Creation/danny-skills-approval-rollover-decisions/_audits/approval-rollover-decisions-20261206/operator-recovery.ps1`. It keeps preview stdout outside the rollover folder and dispatches the sole reviewer with `-ReadOnly -AdHoc -SingleDispatch -Effort high`.

Decisions: `/home/danny/Claude/_Claude-Workspace/Skill Creation/danny-skills-approval-rollover-decisions/_audits/approval-rollover-decisions-20261206/decisions.json`.

Consolidations: `/home/danny/Claude/_Claude-Workspace/Skill Creation/danny-skills-approval-rollover-decisions/_audits/approval-rollover-decisions-20261206/consolidations.json`.

The same drafts are present beside the prepared ledger under `/home/danny/.cache/e043b506/runcopy3/authority-rollover/approval-decisions-2740/`.

## Verification

Measured CT202 budget: 40 CPUs, 56 GiB RAM, approximately 45 GiB available. Six regression shards ran concurrently with one standalone authority lane, within an eight-worker cap, at nice 19 with cache temp roots and the existing inherited admission lease. The spare slot leaves room for fixture subprocesses. No new exclusive job setting or blanket network restriction was imposed. The authority lane runs its named fixtures in order while the six independent regression shards run concurrently.

The initial selection found an uninitialized receipt-origin cache. All remaining selected suites/shards were allowed to finish; that application bug and the consolidation fixture id were fixed together. The complete first rerun passed. A second complete run covers the consolidated shorthand and unknown-id atomicity checks. Initial and subsequent logs remain in this audit folder. No early-stop flags were used.

| Claim | Exact check | Evidence |
| --- | --- | --- |
| Accepted one-shot drops and open/hold guards work, including stacks | test-approval-rollover.ps1 | final-tests/approval-rollover.log: 68 passed |
| Existing stop rollover/review/install behavior remains intact | test-authority-rollover.ps1 | final-tests/authority-rollover.log: 72 passed |
| Digest/bootstrap behavior remains intact | test-authority-digest.ps1 | final-tests/authority-digest.log: 217 passed |
| Authority discovery remains intact | test-authority-discovery.ps1 | final-tests/authority-discovery.log: 27 passed |
| Full named regression selection | test-dt-build-regressions.ps1, six shards | final-tests/results.json and regressions.log |
| SemVer/changelog/plugin policy | verify-versioning-policy.ps1 -BaseRef main -Json | version-policy.json: pass, no errors/warnings |
| Projection and unchanged lifecycle/checkpoint | operator-recovery.ps1 -RunFolder /home/danny/.cache/e043b506/runcopy3 -PreviewOnly | dry-run.log, projection.json, dry-run-source-evidence.json |
| Actual draft semantic coverage | Independent high-effort model review | **Not run; required before installation** |

The authority review outputs in automated tests are fixtures; they establish verifier behavior, not semantic approval of the real-data draft.

Exact combined verification invocation (runner is retained under this invocation's cache):

```bash
cd "/home/danny/Claude/_Claude-Workspace/Skill Creation/danny-skills-approval-rollover-decisions"
TMPDIR=/home/danny/.cache/e043b506/approval-rollover-2740/tmp NO_COLOR=1 nice -n 19 pwsh -NoProfile -File /home/danny/.cache/e043b506/approval-rollover-2740/run-tests.ps1 -Repo "/home/danny/Claude/_Claude-Workspace/Skill Creation/danny-skills-approval-rollover-decisions" -Out "/home/danny/Claude/_Claude-Workspace/Skill Creation/danny-skills-approval-rollover-decisions/_audits/approval-rollover-decisions-20261206/final-tests"
```
