# Phase 2 evidence — staging provisioning (2026-12-23/24)

Recorded from the operator session. No captured command output or GCS
artifact paths were retained in the repo for these runs — this file is
a session record only. Tasks 2.1, 2.2, 2.2a, 2.3, 2.4, and 2.5 are
therefore left unchecked (they require retrievable evidence); re-run
each and save sanitized output or GCS bundle paths here before
checking off. Task 2.5a stays checked: its evidence is the retrievable
PR #29 merge (`be52d9e`).

## 2.1 Reservation sessions

- Reservation acquired (atomic GCS create) before any mutation; ownership
  verified before each mutation.
- Final session run_id `668c3d95c38446a181f6535b729a9646`, generation
  `1798051115671927`. Reservation released only after the VM was
  confirmed `TERMINATED`; on the earlier failed live attempt the
  reservation was retained and reconciled manually after stop.

## 2.2 Provisioning

- `deploy/provision.sh` run on `titan-compiler-vm` with
  `GCL_PROJECT_ID=portfolio-manager-485109`.
- Verified: `/opt/snap-staging` created, `0600` EnvironmentFile skeleton
  with the six canonical keys, staging unit created, service not
  started, `/etc/tmpfiles.d/snap-deploy.conf` provisioned and applied.

## 2.2a Pre-existing files

- No pre-existing non-conforming EnvironmentFile found; the unit was
  created by the provisioner (no untouched-unit case exercised).

## 2.3 Skeleton values

- Verified as generated: `SINK_PROVIDER=gcp`,
  `GCL_LOG_NAME=snap-log-forwarder-staging`, `STARTUP_POLICY=backfill`.

## 2.4 Preflight-only

- Run inside the owned session; all 7 checks passed (2026-12-24).
- Note: `--preflight-only` bypasses `acquire_staging_reservation`;
  ownership was operator discipline, not wrapper-enforced.

## 2.5 Dry-run

- `make deploy-cloud-shell SHA=be52d9e36f85cfefafef8bfc5d2d527bc29ce7fc ENVIRONMENT=staging DRY_RUN_ONLY=1`
  completed: preflight green, tests passed, stopped before transfer.
  No binary, service, or config change. The dry-run required an
  already-`RUNNING` VM and did not start the VM or arm a timer.
- Note: dry-run also bypasses `acquire_staging_reservation`.

## 2.5a remote_run fix

- PR #29, merged `be52d9e36f85cfefafef8bfc5d2d527bc29ce7fc`
  (`fff2c1a`): ssh exit-code capture + `FAKE_SSH_FAIL` regression test.
  Suite passed on the Lima VM harness (exact count not re-verified).
