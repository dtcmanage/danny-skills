# dt-pipeline changelog

- 0.2.8 (2026-12-18): AI-179: workers never interrupt gates, tests or builds (new worker rule); dispatch scans worker logs for Ctrl-C/kill (WORKER_SENT_INTERRUPT) and accepts a declared gate run (-GateLog) only from run-gate.sh exit file and the gate own GREEN/summary markers.

- 0.2.7 (2026-12-16): Use durable Linux CLI dispatch finalization after caller death.

- 0.2.6 (2026-12-16): Model router: per-category roster defaults and bench leaderboard page (M08)

- 0.2.5 (2026-12-13): Fix shared Claude model discovery used by pipeline review dispatch; invalidate legacy parser caches; use Haiku 5.5 for the fast Claude backup and mechanical escalation rung (AI-32).

- 0.2.4 (2026-11-29): Detach Linux dispatch worker streams from the caller terminal; promptly stamp HUP, INT and TERM while preserving terminal intentional stops and ordinary-failure retry.

- 0.2.3 (2026-11-29): Treat model router signal stops as terminal without retry or fallback; correct shared dispatch ownership.

- 0.2.2 (2026-11-23): Build-state template adds the required plain-English status_line field.

- 0.2.1 (2026-11-22): Report artifacts as backticked absolute paths (shared output contract).

- 0.2.0 (2026-11-06): Model router repair: start pipeline coordinators through dt-job workers and dispatch.ps1 instead of native subagents.

- 0.1.5 (2026-10-18): Anchor runnable script paths to resolved skill and repository roots (FS-117).

- 0.1.4 (2026-10-10): Version the inherited orchestration build-state template changes: run status and event cursor.

- 0.1.3 (2026-09-03): Adopt the shared CommonMark-safe local file-link contract: forward-slash destinations, angle brackets for spaces, and backticked literals.

- 0.1.2 (2026-08-30): Review-phase spawn prompt must state dt-review's subagent cap-gate contract: USER_DECISION and A/B/C packages are sent to the orchestrator via SendMessage immediately, never idled on.

- 0.1.1 (2026-07-12): Inherited the established pack-wide versioning policy and release gate.

- 0.1.0 (2026-07-05): Initial release: one-command plan -> dt-review -> dt-build orchestration with stage-aware intake, ~10-minute status pulse, rolling _build-state.md crash-resume checkpoint, prod-write single-threading, end-of-run merge prompt.
