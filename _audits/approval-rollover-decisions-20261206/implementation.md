# Approval rollover decisions — 2026-12-06

Scope: dt-build 2.74.0; isolated branch feat/approval-rollover-decisions. No push, merge, live-run writes, or Command Center changes.

Keep the existing ledger/compose/single independent review/verify/install pipeline. Replace blanket carry requirements with evidence-backed decisions and targeted guards. Default stacked clauses to carry. Resolve milestone scope from immutable approval provenance, including previous rollovers. Preserve protected holds through carry or strictest-wins consolidation and independent review.

Test budget measured on CT202: 40 CPUs, 56 GiB RAM, approximately 45 GiB available; cgroup CPU and RAM limits unbounded. Allocate at most 8 test workers: six existing regression shards plus two authority suites. Use isolated cache temp roots and the repository admission machinery. No blanket network restriction: regression fixtures use their existing fake CLIs, localhost servers and configured dependencies. No nested agents. Full named selection is dt-build regressions plus approval rollover, authority rollover, authority discovery, authority digest. At most two bundled repair rounds with full reruns.

Dry runs use only /home/danny/.cache/e043b506/runcopy3. Retain decisions and projection evidence; preview stdout stays outside rollover folders. A projection does not satisfy independent review or authorize installation.
