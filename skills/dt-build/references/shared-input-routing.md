# Shared-Input Routing

Canonical homes for reusable inputs:
- roadmap contract: `roadmap.md` (producer: dt-roadmap)
- roadmap schema: `skills/dt-roadmap/references/roadmap-schema.md`
- schema validator: `<danny-skills>/skills/dt-roadmap/scripts/roadmap-validator.ps1`
- contracts pack: run-local reference-pack file
- glossary pack: run-local reference-pack file

Phase 7A rules:
- dt-build does not duplicate roadmap schema content.
- File-level entitlements are resolved through `reference-manifest.md`.
- Missing/mismatched entitlement is a hard failure before spawn.

Input routing (roadmap preferred, not required):
- dt-build accepts either a `roadmap.md` or a finalized design (`design-final-*.md` — dt-review's
  current `design-final-<slug>.md` naming — / legacy `design-final.md` / `plan-draft.md`).
- Roadmap detection: frontmatter `schema_version` + a `## Milestones` section → use directly.
- Otherwise treat the input as a design and generate the roadmap via the canonical producer
  `<danny-skills>/skills/dt-roadmap/scripts/build-roadmap.ps1` (dt-build never re-implements milestone parsing).
- A design with no `## Implementation Sequence` / `## Validation Gates` runnable surface yields the
  producer's graceful "No milestones derivable" stop — an explanatory halt, never a crash.
- A standalone `dt-roadmap` pass remains preferred for heavy builds (many milestones, load-bearing/gate
  milestones, or anything needing a separately-reviewed contract).

## Immutable design: milestone gate contract addendum

The existing roadmap schema/coverage validator has no approved-addendum resolver or approval/hash
validation for gate selection. Do not claim its PASS approves a supplemental contract. Its design
coverage comparison still uses the full original `coverage_design` (or `source_artifact`); preserve
that path, exact bytes and SHA-256. Do not rewrite the finalized financial design or replay financial
review merely to adopt this tool capability. A semantic financial scope change is outside this route.

For this bounded capability, use one append-only project document at
`<project>/design/gate-contract-addendum.md`, referenced in roadmap `## Gate contract addendum`.
Record its exact resolved path and SHA-256 there alongside the original design path/SHA-256, the
director's explicit approval provenance (session, decision/reference and approved scope), and each
selected repo-relative config path/SHA-256 and exact scope/command by milestone. The addendum states
only the distinction between declared milestone acceptance and final release coverage; preserve all
financial requirements, parity checks, rehearsal and separate live-write grants. Default milestones
retain release coverage. Final release always uses unchanged root `.ship.json`, never selection.

Before setup or contract revision, the coordinator must read the approval and addendum, recompute
these hashes from their named sources, compare every affected roadmap gate entry with the approved
selection and committed config, and record that comparison in `build-decision-log.md`. Missing,
changed, ambiguous or conflicting bindings block intake. Approvals for tooling alone do not approve
a project's new selection. Append a dated superseding approval entry for any correction; keep earlier
entries and the immutable design byte-for-byte, then refresh roadmap/addendum hashes explicitly.

Use the existing contracts entitlement to carry the binding: create a run-local contracts source
containing the original design, the addendum and selected config bytes, each labeled with original
resolved path/SHA-256, plus approval provenance and roadmap gate entries. Pass its exact path through
`build-reference-pack.ps1 -ContractsSourcePath <run-folder>/contracts-source.md`. The existing
`reference-manifest.md` records the resulting `contracts` pack file hash/size and payload hash;
`spawn-preflight.ps1 -RequiredEntitlements contracts` verifies that immutable pack before dispatch.
Resume checks the same binding and current candidate config; a changed contract requires revision,
not silent replacement of the pack. Neither pack hashing nor the gate recorder authenticates approval.

This is a coordinator intake obligation using existing reference-pack machinery, not a new approval
schema or a coverage-validator exemption. If existing design/coverage checks contradict the proposed
selection, or approval provenance cannot be resolved, report the exact inconsistency as a blocking
finding. Never substitute the addendum for the original coverage design or bypass validator failures.
