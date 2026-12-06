# Exact operator commands

Run on CT202. The commands use this isolated worktree's 2.74.0 runtime. No push or merge is needed. Keep the live build stopped throughout review and installation. New approvals since the dry run default to carry and may change the projection; changed or missing clause ids refuse decisions. If the independent reviewer returns live/loosens/unsafe, revise the draft, compose again and obtain one fresh independent review; never edit review provenance.

Prepare/decide/compose/preview the live run without installation:

```bash
cd "/home/danny/Claude/_Claude-Workspace/Skill Creation/danny-skills-approval-rollover-decisions"
pwsh -NoProfile -File "_audits/approval-rollover-decisions-20261206/operator-recovery.ps1" -RunFolder "/home/danny/.cache/da272b65d0f042c1ac0b63a59a950ef6/books-close-completeness-20261205/financial-build/books-close-completeness-20261205" -PreviewOnly
```

Or run the complete pipeline in one pass, using a fresh folder name (do not run prepare twice against the same folder):

```bash
cd "/home/danny/Claude/_Claude-Workspace/Skill Creation/danny-skills-approval-rollover-decisions"
pwsh -NoProfile -File "_audits/approval-rollover-decisions-20261206/operator-recovery.ps1" -RunFolder "/home/danny/.cache/da272b65d0f042c1ac0b63a59a950ef6/books-close-completeness-20261205/financial-build/books-close-completeness-20261205" -RolloverName "approval-decisions-2740-install"
```

The script contains every exact prepare/decide/compose/preview/review/verify/candidate/install command. Preview stdout and reviewed candidate output go to the run root, outside the rollover folder. The reviewer explicitly uses `-ReadOnly -AdHoc -SingleDispatch -Effort high`, with the existing dispatch provenance checks.

Dry run executed on the copy (no reviewer or installation):

```bash
cd "/home/danny/Claude/_Claude-Workspace/Skill Creation/danny-skills-approval-rollover-decisions"
pwsh -NoProfile -File "_audits/approval-rollover-decisions-20261206/operator-recovery.ps1" -RunFolder "/home/danny/.cache/e043b506/runcopy3" -PreviewOnly
```

Draft decisions: `/home/danny/Claude/_Claude-Workspace/Skill Creation/danny-skills-approval-rollover-decisions/_audits/approval-rollover-decisions-20261206/decisions.json`.

Draft consolidated text and its replacement ids: `/home/danny/Claude/_Claude-Workspace/Skill Creation/danny-skills-approval-rollover-decisions/_audits/approval-rollover-decisions-20261206/consolidations.json`.

Script: `/home/danny/Claude/_Claude-Workspace/Skill Creation/danny-skills-approval-rollover-decisions/_audits/approval-rollover-decisions-20261206/operator-recovery.ps1`.
