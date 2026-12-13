# dt-ship changelog

- 0.6.2 (2026-12-12): Preserve the gated SHA, prove its ancestry in post-deploy main, and verify production against that refreshed commit for release trains and ordinary deploys.

- 0.6.1 (2026-12-05): Accept exact desktop and phone anonymous-lock smoke targets while preserving strict final URL and security checks.

- 0.6.0 (2026-12-03): Add explicit per-URL anonymous locked-page smoke policies with strict evidence validation and stock-driver forwarding.

- 0.5.2 (2026-11-27): Complete chained audits and handoffs with automatic same-turn close-out unless a decision remains or Danny asked to stay open.

- 0.5.1 (2026-11-27): Document existing pre-merge release-tip enforcement and prove a post-release review commit stops at the shipping gate before merge, push or deploy.

- 0.5.0 (2026-11-27): Optional .ship.json "scratch" key runs the gate under the shared ram-scratch helper (per-run RAM temp with budget, headroom, cap and disk fallback); absent key keeps disk.

- 0.4.1 (2026-11-24): Use the shared standard test venv resolver in test preflight and the danny-skills gate, preserving venv PATH for child suites.

- 0.4.0 (2026-11-22): Release-time severity triage at ship time: only critical findings block or re-gate; non-critical ones ship as Known issues via scripts/release-triage.ps1. New -KnownIssuesPath puts the run's known issues in the summary (missing file fails at preflight-known-issues before any mutation); the release summary lists them.

- 0.3.6 (2026-11-22): Ships from Linux: browser-smoke harness resolved from the workspace root, timeout kill and live-process scan without taskkill/CIM, portable dt-build registry dir.

- 0.3.5 (2026-10-22): Commit probe commands now run through Invoke-ShipStep with file-backed std handles; a direct child failed ssh with DuplicatedHandle because ship.ps1 clears std-handle inheritance (tcm-database, 2026-10-22).

- 0.3.4 (2026-10-20): Live-jobs preflight tolerates job records without command/working_directory/status instead of crashing under StrictMode; regression fixture added.

- 0.3.3 (2026-10-20): Refuse to merge and purge a feature worktree that a live dt-job or process still uses (preflight-live-jobs; -AllowLiveJobs to override); regression test in the ship gate.

- 0.3.2 (2026-10-18): Anchor runnable script paths to resolved skill and repository roots (FS-117).

- 0.3.1 (2026-10-13): Read .ship.json from the branch being shipped (worktree or git show), fall back to primary only when absent, and record config_source; preserve on-main and ConfigPath behavior.

- 0.3.0 (2026-10-10): Gate and deploy now run with output on files (never a pipe) and the driver waits only on the launched process, with its own std handles made non-inheritable, so a lingering child (test database, ssh) can no longer hang a ship; optional per-step stepTimeouts (gate/deploy, no defaults, set from measured timings) kill an overrunning step and fail the ship, with an optional timeoutAlertCommand; every run reports timings and step_logs.

- 0.2.1 (2026-09-20): On-main mode ignores uncommitted skill friction logs (_log.md, _log-archive.md), which are version-exempt.

- 0.2.0 (2026-09-20): On-main mode: ship work already committed on main (no feature branch) by gating in the primary tree and skipping merge/purge; explicit -Branch main forces it; no-config outcome is pushed_only. Gate config uses -BaseRef auto.

- 0.1.5 (2026-09-19): Standardized Windows local file links per the shared local file-link contract (conventions.md).

- 0.1.4 (2026-09-03): verify-hash URL probe: fix the cache-buster separator (-like '*?*' treated ? as a wildcard, so every probe requested /version.json&cb=... and an SPA fallback answered with index.html whose first 40-hex run - the Cloudflare beacon token - was reported as the deployed commit); a URL probe now counts only when the body is JSON with a commit field, retries ~3 min on any other body, and records a per-attempt probe_log in the JSON summary.

- 0.1.3 (2026-08-29): Surface merge-feature's worktree_dir_leftover in the ship summary's purged list so a git-deregistered leftover directory is reported instead of failing the ship before push.

- 0.1.2 (2026-07-12): Inherited the established pack-wide versioning policy and release gate.

- 0.1.1 (2026-07-06): verify-hash URL probes now cache-bust and retry (5x15s) to absorb CDN edge lag, reporting probe_attempts; new preflight-cwd step fails fast before any mutation when the invoking shell sits inside the worktree slated for purge
- 0.1.0 (2026-07-05): Initial release: one-command close-out - gate, ff-only merge via git-merge-feature, push, .ship.json-driven deploy with live {HOST} resolution, proof-of-live (commit-hash probe + browser-smoke), guaranteed worktree/branch purge; fail-closed JSON summary.
