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

Downloaded-file sha256 (2026-12-23):

```
ec7f201fd20e7bf6820ff7f59ceef35ad1a49f7998e93c2977dd71972aeba06b  outcome.txt (both bundles)
d60e3ad067b1d402f659416d5a7f47eb33e224fe78df9760032e930054e557b9  git-sha.txt (both bundles)
86e37234cffcc2cb852c1875d1422904701b3ef593e1fe3b05370c7a208b1141  staging cloud-shell-deploy.log
785cfd987a0f0cedebef6daaae8ba03473211e8f0f94e2f0a518656088bbd80a  production cloud-shell-deploy.log
```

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
- Checkpoint path (name only): `/var/lib/snap-log-forwarder/checkpoints.json`.
- Last journal timestamp: `2026-12-03T16:17:44+00:00`.

## 0.3 Staging baseline (`titan-compiler-vm`) — DEFERRED, not done

VM status: `TERMINATED`. No SSH baseline possible without starting the VM,
which is a Phase 2 mutation requiring an owned reservation session.
No baseline and no "unit absent" record exists yet; task 0.3 stays
unchecked. Tasks 2.2/2.4 do not capture the same baseline (preflight
reports only ActiveState and checkpoint meta), so they do not close 0.3.

## 0.4 SHA for all dry-runs/live deploys

`cf3a9d74622b1c074a986445575eb44b97a32f2f` (merge of PR #28), full
40-hex. Ancestry check output (2026-12-23):

```
$ git merge-base --is-ancestor cf3a9d74622b1c074a986445575eb44b97a32f2f origin/main
merge-base --is-ancestor: exit 0 (cf3a9d7 is ancestor of origin/main)
$ git log -1 --format='%H %s' origin/main
cf3a9d74622b1c074a986445575eb44b97a32f2f Merge pull request #28 ...
```

Use this explicit SHA via `make deploy-cloud-shell SHA=...` (Makefile:64-73).
The `-main` targets (Makefile:77-87) resolve `git rev-parse origin/main`
at run time and will diverge from this pinned SHA after the next merge.
