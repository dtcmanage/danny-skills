---
name: dt-ship
description: "One-command close-out for a finished feature: run the build/tests gate, rebase + ff-only merge to main via the shared merge machinery, push, deploy per the repo's .ship.json, PROVE the deploy is live (deployed commit hash must equal local main HEAD, plus browser-smoke on the configured routes), then purge the merged worktree and branch. Trigger on /dt-ship, 'ship it', 'push live', or 'ship and clean tree'. Do NOT use to create branches or worktrees (that is start-work), for design review (dt-review), or for build execution (dt-build)."
metadata:
  version: 0.6.2
  changelog: See CHANGELOG.md.
---

`<skill>` is this SKILL.md folder, resolved through links; `<danny-skills>` is the repo root two levels above it (see `../../references/conventions.md`).

# dt-ship — Merge, Deploy, Prove Live, Clean Up

## Shared Policy Baseline

Apply the shared deterministic and referencing baseline at `../../references/deterministic-reference-policy.md`.

Path resolution is governed by `../../references/conventions.md` (resolve from this `SKILL.md` location, never from `pwd`).


The single close-out command for a finished feature. "Ship it" has historically meant four separate failure modes: deploys reported done that were not live, merged worktrees left behind, stale hardcoded host IPs, and re-asking for permission mid-chain. This skill runs the whole chain deterministically and refuses to say "shipped" until the live system proves it: the deployed commit hash must match the local `main` HEAD and every configured smoke route must pass in a real browser.

Git policy is `_Claude-Workspace\00_Resources\git-workflow.md` — pushing `main` IS the ship, the build/tests gate must pass before any merge, never force-push, never `--no-ff`. This skill does not redefine any of it; it executes it.

## Input

Optionally a branch or worktree name ("ship it" alone auto-detects: the current branch if not `main`, else the single feature branch). Danny's "ship it" / "push live" instruction is itself the approval for the entire chain — merge, push, deploy, purge. Do not re-ask at any step.

## Procedure

1. **Resolve the surface.** Identify the repo's primary tree and the feature branch/worktree in play. When the finished work is already committed on `main` and no feature branch exists (a Light-tier change, or a feature merged earlier), the driver runs in **on-main mode**: it requires a clean primary tree on `main`, runs the gate there, skips merge and purge (`on_main: true`, both listed in `skipped`), then pushes, deploys, and proves live as usual. Pass `-Branch main` to force this mode when unrelated feature branches exist. Never hand-run the chain because the work is already on `main`. If Danny named it, pass it as `-Branch`; otherwise let the script auto-detect. If the script reports ambiguity (multiple candidate branches), ask which one — that is the only permitted question.

2. **Run the gate, then the chain, via the deterministic driver:**

   ```bash
   pwsh -NoProfile -File "<skill>/scripts/ship.ps1" -RepoRoot "<repo path>" -Branch "<name>" -Json
   ```

   Run the driver with the shell located in the primary tree, never from inside the feature worktree — on Windows the purge cannot delete the directory the invoking shell occupies (the script fails fast at `preflight-cwd` if you do).

   The script, fail-closed (the first failing step stops everything and names itself in `failed_step`):
   - loads `.ship.json` from the branch being shipped: its worktree copy when checked out, otherwise its committed copy via `git show`; falls back to `<primary>\.ship.json` only when the branch has no config (on-main mode uses the primary copy; schema: `references/ship-config.md`; override with `-ConfigPath`),
   - refuses before any mutation (`failed_step: preflight-live-jobs`) when a queued or running dt-job in any registered run, or any live process, names the feature worktree, since the purge would delete it mid-run; pass `-AllowLiveJobs` only when those jobs no longer need the tree,
   - runs the config's `gateCommand` (build/tests) inside the feature worktree — a red gate means NOT merged, NOT shipped,
   - merges by calling `<danny-skills>/skills/git-merge-feature/scripts/merge-feature.ps1 -PurgeWorktree` (rebase, ff-only merge, branch delete, worktree removal — the shared machinery, never reimplemented),
   - sweeps for leftovers: any surviving worktree or branch for the merged feature is removed, but only when fully merged and clean,
   - pushes `main` to origin (pushing `main` IS the ship),
   - deploys via `deployCommand`, substituting `{HOST}` from `hostResolveCommand` output so a moved VM IP can never go stale in config,
   - preserves the merged, pre-deploy `main` commit as `gated_head`; after successful deploy (or `-SkipDeploy`), resolves current `main` into `local_head` and proves `gated_head` is its ancestor using `git merge-base --is-ancestor`. Apply this to every deploy, without detecting command names. Release trains may append native-version preparation commits; missing main, unrelated history or a git ancestry error fails at `verify-ancestry` with `status: not_shipped`, before any production probe,
   - probes `prodCommitProbe` (url or command) for the deployed commit hash and compares it to the post-deploy `local_head`. A stale pre-train SHA fails even though it passed the gate. Unchanged main retains the ordinary proof behavior, including abbreviated probe hashes (a URL probe counts only when the body is JSON with a `commit` field — an HTML shell or any other body is "not propagated yet" and is retried with a fresh cache-buster for ~3 min; `probe_attempts` and a per-attempt `probe_log` land in the JSON),
   - runs the browser-smoke harness (`00_Resources\tools\browser-smoke\smoke.mjs`) against every `smokeRoutes` URL,
   - emits one JSON summary: `status`, `failed_step`, `config_source`, `merged`, `pushed`, `deployed`, `hash_match`, `gated_head`, `local_head`, `gated_head_is_ancestor`, `ancestry_exit_code`, `prod_commit`, `probe_attempts`, `probe_log [{attempt, status, content_type, outcome, commit, match}]`, `smoke [{route, pass}]`, `purged`, `skipped`, `rerere_enabled`.

   When the ship follows a dt-build run, pass `-KnownIssuesPath "<run-folder>/deferred-findings.md"` so the summary's `known_issues` lists the findings shipped as known issues (a named file that is missing fails at `preflight-known-issues` before any mutation).

   If no `gateCommand` is configured, run the repo's build/tests yourself in the feature worktree BEFORE invoking the script; only invoke it on green. Never invoke `-SkipGate` unless you just ran the gate by hand and it passed.

3. **No ship config?** If `.ship.json` does not exist, the script still merges, purges, and pushes, then exits with `status: merged_only` and `deploy`/`verify-hash`/`smoke` in `skipped`. Report exactly that: "merged and pushed, but deploy and live verification were SKIPPED — this repo has no ship config," and offer to scaffold a `.ship.json` from the worked examples in `references/ship-config.md`.

4. **Interpret the result honestly.**
   - `status: shipped` — hash matched and every smoke route passed. Only now may you say it is shipped.
   - `status: not_shipped` — ancestry was not proven, the hash mismatched or a smoke route failed. Report LOUDLY: "NOT SHIPPED" leads the response, with the gated/post-deploy hashes and ancestry exit code, mismatched live hash or failing routes and screenshots from the smoke harness. Then drive to a fix — do not stop at the diagnosis.
   - `status: merged_only` — merged and pushed, deploy/verify skipped (no config). In on-main mode the same outcome is `status: pushed_only`.
   - `status: failed` — report `failed_step` and `error_message`; nothing after that step ran.

4a. **Triage any finding raised at ship time.** A review note, a spot check, or an observation on the live system that is not itself a hash or smoke failure goes through release-time triage (Danny, 2026-11-22; `00_Resources/build-process.md`): write it as a findings JSON and run `pwsh -NoProfile -File "<danny-skills>/scripts/release-triage.ps1" -FindingsPath <file> -Stage ship -RunFolder <run-folder> -Json` (a ship with no dt-build run uses the repo's `.dt-build/adhoc/` folder). Only a critical finding blocks — `core-flow` (broken core user flow), `data-loss`, `security`, `deploy-rollback` (broken deploy or rollback) — and only that one gets a fix and a fresh gate. Everything else (docs wording, cosmetic UI, a small edge-case bug, test or doc hygiene) ships the already-gated candidate unchanged, is logged under `## Known issues` in `deferred-findings.md`, and is fixed next release; never re-run the gate for it. A hash mismatch or failing smoke route is critical by definition and stays `not_shipped`.

5. **Report a verification table.** One row per claim: what was done, how it was checked, and the concrete evidence. At minimum: gate (command + exit code), merge (commit range), push (origin main), deploy (command exit), hash proof (`prod_commit` vs `local_head`), each smoke route (pass + screenshot path), purge (worktrees/branches removed — quote `purged`, and confirm `git worktree list` shows only the primary tree). Then a **Known issues** list in the release summary: every entry of `known_issues` plus any found at step 4a, each with what, where and why it does not block — or "none". If `rerere_enabled` is `false`, suggest `git config --global rerere.enabled true`.

6. **Chain if asked.** If Danny's request included an audit or handoff ("ship it and audit sess", "ship and hand off"), invoke `dt-session-audit` / `dt-handoff` after the ship report — a model step, not part of the script.
   Complete the audit's final Session Close-out step in the same turn: if no decision for Danny remains and he has not asked to keep the session open, run the Command Center close command from `00_Resources/build-process.md` § Session close-out with `--summary` and `--left-off`, then give the final reply. Never ask for confirmation or wait after the audit. Outside Command Center, say it is done and end. If a decision remains, state it and stay open; child sessions report it to their master.

## Rules

- Never force-push, never `--no-ff`, never rewrite history. The script only ever fast-forward pushes `main`.
- Never skip the gate. A red or unrun gate means the merge does not happen.
- Only critical findings block a release (step 4a). A non-critical finding never stops, re-gates or reopens a gated candidate; it ships as a known issue.
- Never claim shipped without the live proof: `gated_head_is_ancestor: true`, `hash_match: true` AND all smoke routes passing. "The deploy command exited 0" is not shipped.
- The "ship it" instruction is the single approval for the whole chain. Do not re-ask before the merge, the push, the deploy, or the purge.
- This skill never creates branches or worktrees (that is `start-work`) and never does design review (that is `dt-review`).
- Purge is safe-by-construction: worktrees and branches are removed only after a confirmed ff-only merge and only when the tree is clean. Never remove a worktree another live session may still be in.
- `-SkipDeploy` (deploy already ran externally) still runs the hash probe and smoke — the proof is never optional when a config exists. `-SkipPush` is for deliberately local-only repos only.
- Shipping must be fast and never hang silently. Set `stepTimeouts` only for steps that run every ship and have a known runtime (from the summary's `timings`), at that runtime plus a few minutes; never a blanket generous default. If a ship runs past its known duration with no limit configured, check on it immediately rather than waiting. After any ship, compare `timings` to the configured limits and propose tightening or adding one when a step's runtime is now well established.
