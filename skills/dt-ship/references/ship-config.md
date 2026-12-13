# .ship.json — Per-Repo Ship Config for dt-ship

Lives at the repo root: `<repo>\.ship.json`. Read from the branch being shipped by `<skill>/scripts/ship.ps1`: use the branch's worktree copy when checked out, otherwise extract its committed copy with `git show` to a temporary file under `step_logs`. Fall back to the primary-tree copy only when the branch has no config. On-main mode reads the primary-tree copy; `-ConfigPath` overrides selection. The JSON summary's `config_source` records the file used (null when no config exists). No config means dt-ship stops after merge + purge + push (`status: merged_only`) — deploy and live verification are skipped and reported as skipped.

## Schema

| Key | Type | Required | Meaning |
| :---- | :---- | :---- | :---- |
| `deployCommand` | string | yes | PowerShell command line that performs the deploy. Run via `pwsh -NoProfile -Command`. `{HOST}` is substituted before execution. Nonzero exit = ship fails at `deploy`. |
| `deployCwd` | string | no | Working directory for `deployCommand`. Absolute, or relative to the repo's primary tree. Default: the primary tree. |
| `prodCommitProbe` | object | yes | How to read the commit hash that is actually live. Exactly one of: `url` — an HTTP(S) endpoint that returns JSON with a `commit` field holding the deployed SHA (e.g. a `version.json`); any non-JSON body (an SPA shell, an error page) is treated as not-yet-propagated and retried for ~3 min, never mined for a hash; `command` — a PowerShell command whose output contains the SHA (e.g. an ssh `cat RELEASE_SHA`), matched as the first 40-hex (falling back to 7-40-hex word) run. The result is compared against local `main` HEAD. No hash or a mismatch = `status: not_shipped`. `{HOST}` is substituted in both forms. |
| `smokeRoutes` | array of strings | no | URLs the browser-smoke harness must pass after the hash check (Playwright Chromium; fails on missing page, console errors, page errors, failed document/script/css/fetch/xhr requests). `{HOST}` is substituted. Empty/absent = smoke is skipped (recorded in `skipped`). |
| `hostResolveCommand` | string | no | PowerShell command whose last output line is the current host (IP or DNS name). Its output replaces every `{HOST}` token in `deployCommand`, `prodCommitProbe`, and `smokeRoutes`. This is the fix for stale hardcoded VM IPs: resolve the address live at ship time, never bake it into config. Required if any value uses `{HOST}`. |
| `gateCommand` | string | no | Build/tests command run inside the feature worktree BEFORE the merge. Nonzero exit = nothing merges. If absent, the model must run the gate by hand before invoking `ship.ps1`. |
| `smokeHarnessPath` | string | no | Override for the smoke harness. Default: `D:\Claude\_Claude-Workspace\00_Resources\tools\browser-smoke\smoke.mjs`. |
| `smokeRoutePolicies` | array of objects | no | Optional exact-URL anonymous lock policy entries; see below for the strict two-field schema and observation contract. Other routes retain strict defaults. |
| `stepTimeouts` | object | no | Hard limits in whole seconds, keys `gate` and/or `deploy` only. A step that runs past its limit has its whole process tree killed and the ship fails at that step. **No defaults.** Set a limit only on a step that runs on every ship and whose runtime is known from the `timings` field of past runs; make it that runtime plus a few minutes (a 50-75 s step gets ~180-240 s, never 10 minutes). Leave unmeasured steps out. |
| `timeoutAlertCommand` | string | no | PowerShell command run from the primary tree when a step hits its `stepTimeouts` limit, before the ship fails. Tokens: `{STEP}`, `{SECONDS}` (the limit), `{LOG}` (the step's stdout log). Use it to email the operator. Alert failures are ignored so they never mask the timeout. |
| `scratch` | object | no | RAM scratch for the gate on the Linux session host: `{"mode": "auto"\|"ram"\|"disk", "capGb": N}`. The gate runs under `_system-tools/ram-scratch` (`exec --cap-gb N --mode M`), which points TMPDIR/TMP/TEMP at a per-run RAM folder when the shared budget and memory headroom allow, falls back to disk by itself, stops and reruns on disk a run that passes its cap (`auto`), and cleans up. **Absent means disk with no wrapper.** Opt in only for gates whose throwaway I/O (temp, test DBs, browser profiles) is measured to benefit; logs and evidence still go to disk. Policy: `00_Resources/ops-conventions.md` "RAM scratch (CT202)". dt-build's `record-gate.py` honours the same key. |

All strings use plain ASCII quotes. `{HOST}` is the only substitution token in deploy/probe/smoke values; `{STEP}`, `{SECONDS}`, and `{LOG}` apply only to `timeoutAlertCommand`.

## Release-train commit proof

No train-specific config or command-name detection is needed. For every configured deploy,
preserve the merged pre-deploy `main` SHA as `gated_head`. After `deployCommand` exits zero,
resolve current `refs/heads/main` as `local_head` and require
`git merge-base --is-ancestor <gated_head> <local_head>` to exit zero before probing production.
The same refresh and ancestry check runs with `-SkipDeploy` for proof-only recovery.
Missing/unresolvable main, unrelated history, or a git ancestry error fails closed at
`verify-ancestry` (`status: not_shipped`); production is never probed on that failure.

The probe must match this post-deploy `local_head`, so a train that appends native-version
preparation commits can pass while production serving the old gated SHA fails. Unchanged
main keeps existing URL retry, command single-shot, abbreviated-hash and smoke behavior.
The summary exposes both SHAs, `gated_head_is_ancestor` and `ancestry_exit_code` (zero means
proven; one means non-ancestor; other exit codes mean git error; null means not checked).
Without a config there is no deploy proof and the ancestry fields remain null.
`gated_head` names the pre-deploy merged candidate even when the gate was explicitly skipped;
ancestry proves commit inclusion, not independent testing of commits appended by the deploy.
The deployment owns preparation and validation of those commits. No push or gate is added
after deployment. The proof uses a fixed snapshot immediately after deploy; it does not lock
main against concurrent writers during the production probe or smoke checks.

## Optional per-URL anonymous lock policy

`smokeRoutePolicies` is an optional array. Each entry has exactly two fields:

```json
{
  "smokeRoutePolicies": [
    {"kind":"anonymous-locked-cc-v1","targetUrl":"https://cc.example.test/"}
  ]
}
```

Targets must be unique and appear verbatim in the existing `smokeRoutes` string
array. All routes are retained and executed. The driver forwards the matching
entry using the stock harness's `--route-policy-json` interface; all other URLs
remain strict. Targets are canonical HTTPS URLs with exactly the literal path
`/`, `/d/`, or `/p/`, without credentials, query, fragment, wildcard or `{HOST}`.
Literal 127.0.0.1 HTTP URLs with the same three paths support local tests.
The requested URL and final page URL must each equal `targetUrl` exactly;
redirecting to another allowed path still fails.
Unknown fields/kinds and malformed arrays fail before gate/merge. Runs without
this property retain strict behavior. Screenshots use the driver's per-run
`step_logs/smoke` directory.

The harness validates the full observation contract: original source-defined
same-origin GET denials, signed-out/enforced/untrusted auth state, visible lock
dialog and hidden/inert/aria-hidden protected app. It preserves every console
error and pairs only native resource 401 errors to actual original denials. At
most two missing unique original denial bodies may receive one independent
same-context read-only denial GET each, bracketed by separate public auth-state
checks. Available wrong bodies and other fatal observations send no denial
probes. The fixed missing-URL plan never expands for late arrivals; final original
rows must reconcile with successful unique probes and the same two-URL cap.
Original UNAVAILABLE bodies remain unknown historical bytes. Independent probes
prove current denial only; an available wrong body fails with no fallback.
Wrong-status bodies are NOT_READ; cookie diagnostics contain redacted metadata.
Successful nonpublic data responses and visible app text outside the source
hidden boundary fail. Public static bootstrap still follows source exemptions.
Context closure has a deadline and cannot block independent browser closure;
cleanup errors remain failures. Success verifies the anonymous locked surface; authenticated unlock is
untested. Hidden/inert/aria-hidden containers do not exempt visible, nonzero-rect
descendants, including canvas; unknown paint is no exemption. DOM diagnostics
are result instrumentation only. A current application negative alone does not
prove tool failure: local positives/negatives may qualify the shared tool while
the frozen application case remains rejected, with no public positive or
authenticated unlock claim. See the maintained browser-smoke README for exact paths, body rules,
timeouts and provenance. No global ignore or authentication option is added.

## Step output and timings

`gateCommand` and `deployCommand` run as their own process with stdin, stdout, and stderr on files under the
run's `step_logs` directory (reported in the JSON summary), never a pipe. The driver waits on that process alone,
so a long-lived child such as a test database server or an ssh control master cannot hold the ship open, and
ship.ps1 clears the inherit flag on its own std handles so such a child cannot hold the caller's capture open
either. Every run records `timings` (seconds per step); use them to set or tighten `stepTimeouts`.

## Example 1 — Cloudflare/wrangler-style web deploy (thai-capital-website)

The website repo already owns its deploy logic in its own `ship.ps1`; the ship config just calls it. The probe reads the commit hash the site publishes at build time; smoke covers the pages that have historically been reported live when they were not.

```json
{
  "gateCommand": "npm run build",
  "deployCommand": "pwsh -NoProfile -File .\\ship.ps1",
  "deployCwd": ".",
  "prodCommitProbe": {
    "url": "https://thaicapital.com/version.json"
  },
  "smokeRoutes": [
    "https://thaicapital.com/",
    "https://thaicapital.com/tearsheet"
  ]
}
```

Requirement on the repo side: the build must emit the current commit SHA into a publicly served file (e.g. `public/version.json` containing `{"commit": "<sha>"}` written from `git rev-parse HEAD` in the build step). Without a live commit endpoint there is no hash proof and dt-ship cannot report `shipped`.

## Example 2 — SSH-to-VM deploy with live IP resolution (tcm-dashboard-01 style)

The VM's public IP is never hardcoded: `hostResolveCommand` asks Azure for it at ship time and the result replaces `{HOST}` everywhere. The deploy pipes a repo-local `deploy.sh` to the VM (per the multi-host rule: no heredocs into PowerShell); the probe reads the SHA the deploy script stamps on the box.

```json
{
  "gateCommand": "python -m pytest tests",
  "hostResolveCommand": "az vm show -d -g tcm-rg -n tcm-dashboard-01 --query publicIps -o tsv",
  "deployCommand": "Get-Content .\\deploy.sh -Raw | ssh azureuser@{HOST} 'bash -s'",
  "deployCwd": ".",
  "prodCommitProbe": {
    "command": "ssh azureuser@{HOST} 'cat /opt/app/RELEASE_SHA'"
  },
  "smokeRoutes": [
    "http://{HOST}:8080/health",
    "http://{HOST}:8080/dashboard"
  ]
}
```

Requirement on the repo side: `deploy.sh` must end by writing the deployed commit SHA to the probed location, e.g. `git -C /opt/app rev-parse HEAD > /opt/app/RELEASE_SHA` (or copy the SHA it deployed). The probe then proves the box is running exactly what just merged to `main`.

## Scaffolding a new config

When dt-ship reports `merged_only` (no config), offer to scaffold: pick the example that matches the repo's deploy shape, fill in the real commands, and add the commit-SHA publication step to the build/deploy if it does not exist yet. Commit `.ship.json` to the repo — it is per-repo config, not skill config.

## Gate commands that compare against a base ref

A `gateCommand` runs in the feature worktree on a normal ship and in the primary tree in on-main mode, so
it must not hardcode a base that is only valid in one of them. For danny-skills, pass `-BaseRef auto` to
`<danny-skills>/scripts/verify-versioning-policy.ps1` and `tools/build-plugin.ps1`: they resolve `main` on a feature
branch, `HEAD` on dirty `main`, and the prior plugin-release commit on clean `main`. Log-only commits
(`_log.md`, `_log-archive.md`) after the release commit do not move that boundary.

For danny-skills, the release commit is the latest commit touching `.claude-plugin/plugin.json`.
The version gate already rejects a clean feature candidate with substantive commits after it
(`RELEASE_COMMIT_NOT_TIP`) before merge/push; clean main uses `RELEASE_COMMIT_NOT_HEAD`.
Preserve the friction-log exemption. Finish review fixes before the final release bump, commit,
then run the configured gate on that clean candidate. Dirty-tree validation is an authoring check,
not proof of a committed release. This invariant belongs to the danny-skills version gate; generic
repositories need no plugin release commit or equivalent rule.
