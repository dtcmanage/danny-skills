# Authority bootstrap budget repair

Baseline main/HEAD: acba5dbf4a6b917bde6c06991fc7693120e41903.
Isolated worktree: /home/danny/Claude/_Claude-Workspace/Skill Creation/danny-skills-authority-bootstrap-budget;
branch fix/authority-bootstrap-budget. Origin default: main. Initial status clean.

Measured CT202: 16 CPUs, 43,689 MiB available, load 1.07/1.49/1.72.
Four independent fixture processes admitted concurrently; existing Enter-RuntimeTestSuite
mutex serializes their execution. Named serial reason: repository runtime suite admission
protects shared runtime identity/fixtures. No exclusive_reason added or admission bypassed.
TMPDIR and raw logs: /home/danny/.cache/771a8f6465bd49d2b7fd57dfbd70051c/budget-tests/.

Mechanism: verify-authority-digest.ps1 sums full checkpoint + deterministic Markdown
index + mandatory original chars. Shared AuthorityReadCeilingChars gates both bootstrap
and rollover. Save-DtJobApprovals verifies the old digest before receipt mutation and
rebuilds after it. Its verification invokes a fresh script, so no coordinator in-memory
reload is needed. Old 96000 manifests fail constant validation: rebuild before approve.
No receipt, restriction, STOP rule, independent review, gate, recorder or hashing guarantee changed.
128000 is bounded headroom, not unlimited accumulation. managed-resume.md documents
composition, local 200k/220k compaction capacity, token-proxy caveats and hard refusal.

Read-only run inspection: awaiting seq 1040, operation m03-seq1030-isolation-discrepancy.
Existing manifest: mandatory originals 68084 chars; Markdown 20708 chars; checkpoint
is /home/danny/Claude/_Claude-Workspace/OneDrive Migration/File Sorter/release-speed/vault-connection/build/_build-state.md.
No commands were run against the coordinator and no files written inside the registered run.

Release owner must run the configured gate on the final candidate:
`pwsh -NoProfile -File scripts/run-gate.ps1 -BaseRef auto` (from the release checkout).
Then the authorized dt-ship flow performs ff-only merge/push, plugin build, skill junction
verification, and live commit proof. This worker performs none of those release actions.
Reconcile any advanced main and regenerate versions before the gate; current main must
remain an ancestor. Do not treat the focused fixture tests as the complete release gate.

After publishing, the owning director (not this worker) must recheck that the operation
and seq are unchanged, rebuild/verify the digest with the published runtime, then approve.
No sequence selector exists; the supported control API binds the current operation.

```bash
cd "/home/danny/Claude/skills/dt-build/scripts"
pwsh -NoProfile -File build-authority-digest.ps1 -RunFolder "/home/danny/Claude/_Claude-Workspace/OneDrive Migration/File Sorter/file-sorter/.dt-build/batch8-vault-20261215" -BuildStatePath "/home/danny/Claude/_Claude-Workspace/OneDrive Migration/File Sorter/release-speed/vault-connection/build/_build-state.md"
```

```bash
cd "/home/danny/Claude/skills/dt-build/scripts"
pwsh -NoProfile -File verify-authority-digest.ps1 -RunFolder "/home/danny/Claude/_Claude-Workspace/OneDrive Migration/File Sorter/file-sorter/.dt-build/batch8-vault-20261215" -BuildStatePath "/home/danny/Claude/_Claude-Workspace/OneDrive Migration/File Sorter/release-speed/vault-connection/build/_build-state.md" -PreferDigest
```

```bash
cd "/home/danny/Claude/skills/dt-build/scripts"
pwsh -NoProfile -File invoke-dt-job-control.ps1 approve -RunFolder "/home/danny/Claude/_Claude-Workspace/OneDrive Migration/File Sorter/file-sorter/.dt-build/batch8-vault-20261215" -Operation "m03-seq1030-isolation-discrepancy" -Reason "Approve tooling-only F1-F7 correction, retained read-only fleet2 native capability probes, and fresh independent review; no VM creation, secret access, production or product change; separate approval required before live restore; J0227 must never run." -Json
```

Inspect the receipt echo and use the normal launch watch/await-coordinator-start path.
No live recovery was rehearsed or executed: explicitly prohibited. The operation-specific
authorization decision remains with the owning director; this command grants only its
stated tooling scope after that decision.

Capacity checks: `rg -n model_auto_compact_token_limit /home/danny/.codex/config.toml` returned 200000; JSON inspection of /home/danny/Claude/settings.json env.CLAUDE_CODE_AUTO_COMPACT_WINDOW returned 220000. No credentials printed.

Initial selection: discovery 27, STOP rollover 72, approval rollover 68 checks passed; digest fixture failed at its unsupported builder option before parsing JSON. Classified test setup, fixed in one bundle (supported invocation and admission assertion, larger open-receipt payload), full selection rerun as round1.

Final focused selection (round1): 395 checks passed, zero failures: authority-digest 228,
authority-discovery 27, authority-rollover 72, approval-rollover 68. Exact suite command
for each name: `pwsh -NoProfile -File skills/dt-build/scripts/tests/test-<name>.ps1`.
No early-stop flags. Full four-suite selection rerun after the bundled fixture fix;
one fix round used. Each suite uses its own GUID temp root under the cache TMPDIR.
Boundary checks accept 32000, 32001 and 128000, refuse 128001; manifest pin mismatch,
missing/changed sources, forged digest, protected open-stage clauses and archive tampering
remain fail-closed. Regression includes 47 open M03 receipts, no STOP or acceptance,
full current restriction, notes and state, combined authority above the former ceiling.

Deterministic bumps: dt-build 2.76.7 -> 2.76.8; plugin 1.4.59 -> 1.4.60.
`pwsh -NoProfile -File scripts/verify-versioning-policy.ps1 -BaseRef main -Json`
exited 0; retained compact JSON beside this report. `git diff --check` exited 0.
Main did not advance during this invocation (acba5db baseline); recheck at release.
Focused tests exercise no vendor/network service or SSH dependency; release gate may
need its normal configured credentials and dependencies. No blanket network restriction applied.
Residuals: character count is not a token guarantee; unusually token-dense text may hit
observed-context guard first; further open-stage growth beyond 128000 still stops.
Live seq1040 recovery and observed-transcript confirmation remain unexecuted by design.
