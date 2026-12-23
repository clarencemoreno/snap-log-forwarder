# Phase 0 evidence — baseline capture (2026-12-23)

Read-only only. No VM mutation, no secret values printed.

## 0.1 Dec 21 failure evidence

Both bundles downloaded from
`gs://titan-project-10122026-snap-deploy-evidence/snap-log-forwarder/f5514b87a4e0f043b027486ef7e26d6a53bf4a2e/`
and verified:

- `20261221T091400Z` (staging, `titan-compiler-vm`): `outcome.txt: failure`;
  log line `cloud-shell-deploy: remote preflight failed; runtime VM was not changed`.
- `20261221T095500Z` (production, `portfolio-manager-rust`): `outcome.txt: failure`;
  same preflight-failure line.

## 0.2 Production baseline (`portfolio-manager-rust`, RUNNING)

Captured via IAP tunnel + SSH as `clydemoreno_gmail_com` (POSIX user from
`gcloud compute os-login describe-profile`; the email prefix would be wrong).

- Unit: `ActiveState=active`, `MainPID=72234`, `User/Group=clydemoreno_gmail_com`,
  `Restart=on-failure`, `KillSignal=2`, `TimeoutStopUSec=45s`,
  `ExecStart=/usr/local/bin/snap-log-forwarder`,
  `EnvironmentFiles=/etc/default/snap-log-forwarder`.
- Running exe: `/usr/local/bin/snap-log-forwarder`,
  sha256 `e5b0fce3c64aba66b4524bc4dbce1b4d3009e1333f5014ea0d1313d31c0a3604`,
  mtime `2026-12-03 10:53:36 UTC`, size 8829272.
- EnvironmentFile key names only: `SINK_PROVIDER`, `SOURCE_PATHS`,
  `STARTUP_POLICY`, `CHECKPOINT_PATH`, `GCL_PROJECT_ID`, `GCL_LOG_NAME`,
  `GCL_RESOURCE_TYPE`, `POLL_INTERVAL_MS`, `GCL_BATCH_FLUSH_MS`, `RUST_LOG`.
- Last journal timestamp: `2026-12-03T16:17:44+00:00`.

## 0.3 Staging baseline (`titan-compiler-vm`)

VM status: `TERMINATED`. No SSH baseline possible without starting the VM,
which is a Phase 2 mutation requiring an owned reservation session.
Baseline unit check deferred to Phase 2 (task 2.2/2.4).

## 0.4 SHA for all dry-runs/live deploys

`cf3a9d74622b1c074a986445575eb44b97a32f2f` (merge of PR #28), full
40-hex, ancestor of `origin/main` (verified with `git fetch` + `git log`).
