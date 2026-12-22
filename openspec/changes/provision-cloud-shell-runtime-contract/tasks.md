# Tasks: Provision the Cloud Shell Runtime Contract

All tasks are unchecked until done with evidence. Do not skip phases:
staging acceptance gates production migration.

## 0. Evidence and baseline (read-only)

- [ ] 0.1 Record the Dec 21 failure evidence: download both
      `f5514b87…` evidence bundles (staging `20261221T091400Z`, production
      `20261221T095500Z`) and confirm `outcome.txt: failure` and the
      preflight-failure log line for each.
- [ ] 0.2 Capture the current production baseline read-only via IAP SSH:
      `systemctl show` for `snap-log-forwarder` (ExecStart, EnvironmentFiles,
      KillSignal, TimeoutStopUSec), binary path/digest/mtime, EnvironmentFile
      key names only, checkpoint path (name only), and last journal timestamp.
      Record in a local note; print no secret values.
- [ ] 0.3 Capture the same baseline for staging (`snap-log-forwarder-staging`
      if present) or record "unit absent" as the baseline.
- [ ] 0.4 Fetch `origin/main` and record the full 40-hex SHA to be used for
      all dry-runs/live deploys. The SHA must be a full merged commit
      (not abbreviated, not a branch name) and an ancestor of `origin/main`;
      record the SHA and the ancestry check output in evidence.

## 1. Preflight diagnostics (code, local tests only)

- [ ] 1.1 Refactor the remote preflight in `deploy/cloud-shell-deploy.sh`
      into a non-aborting collector: each check records its actual value
      and pass/fail; the live gate uses the same collector and fails if any
      check fails (strictness preserved). The collector also reports
      `ActiveState` and the pre-deploy `CHECKPOINT_PATH` size/mtime.
- [ ] 1.2 Add a `--preflight-only` mode: prints one pass/fail line per
      check with the actual value, exits non-zero on any failure, and
      bypasses `start_staging_vm_if_needed` and `schedule_staging_auto_stop`
      entirely — no VM start, no timer, no build, no transfer, no config
      change.
- [ ] 1.3 Move evidence-directory initialization and the `finish` trap
      before the host/SHA/auth checks so early failures are captured in
      evidence; include the per-check diagnostic output in the evidence
      bundle for both success and failure outcomes.
- [ ] 1.4 Exempt `DRY_RUN_ONLY=1` and `--preflight-only` from the
      production `--confirm-production` gate (live production still
      requires it plus the interactive `DEPLOY` prompt). Update
      `deploy/tests/test_cloud_shell_deploy.sh:37-39` accordingly.
- [ ] 1.5 Add focused tests covering: `--preflight-only` success and each
      failing check (stubbed per check), proof that preflight-only never
      invokes `deploy.sh`, `gcloud compute scp`, VM start, or auto-stop
      scheduling, and the dry-run confirmation exemption.
- [ ] 1.6 Run locally: `make test-cloud-shell-deploy`, `make deploy-lint`,
      `make test-deploy`. All must pass before any VM work.

## 2. Staging provisioning

- [ ] 2.1 Start `titan-compiler-vm` if `TERMINATED`/`STOPPING` (clearing any
      stale termination schedule first, as PR #23 does).
- [ ] 2.2 Run `deploy/provision.sh` on the VM with an explicit
      `GCL_PROJECT_ID=portfolio-manager-485109`. Confirm it creates
      `/opt/snap-staging`, `/run/lock/snap-deploy`, the `0600` EnvironmentFile
      skeleton with the six canonical keys, and the staging unit — and does
      not start the service. Note: `provision.sh` installs the Rust toolchain
      via rustup only if `cargo` is missing (`provision.sh:151-162`).
- [ ] 2.2a If staging has a pre-existing non-conforming EnvironmentFile or
      unit, `provision.sh` will refuse to repair it: stop, back up the
      existing files with checksums, and decide explicitly (repair by hand
      or re-provision from a clean state) — never force the provisioner.
- [ ] 2.3 Verify the generated skeleton already sets `SINK_PROVIDER=gcp`,
      `GCL_LOG_NAME=snap-log-forwarder-staging`, and
      `STARTUP_POLICY=backfill` (`provision.sh:200-210`). Make no manual
      edits unless a value is genuinely wrong; any edit must be re-validated
      against `provision.sh`'s canonical-form rules.
- [ ] 2.4 Run `--preflight-only` for staging from Cloud Shell; all checks
      must pass. Save the diagnostic output as evidence.
- [ ] 2.5 Run the dry-run:
      `make deploy-cloud-shell SHA=<full-merged-sha> ENVIRONMENT=staging DRY_RUN_ONLY=1`
      (or `make deploy-cloud-shell-staging-main` only after a dry-run passes).
      Confirm no binary, service, or config change (the VM may be started
      and its auto-stop scheduled, as in the existing dry-run path).
- [ ] 2.6 Live staging deploy (staging target only, isolated config).
      Require all six wrapper steps, `/proc/<MainPID>/exe` digest matching
      the manifest, a fresh staging Cloud Logging record, and checkpoint
      meta that changed between the pre-deploy capture (task 1.1) and the
      post-deploy verification.
- [ ] 2.7 Forced health-failure drill on staging: inject the failure by
      running `deploy.sh` directly with a failing `HEALTH_CHECK_CMD`
      (the wrapper does not expose it through `DEPLOY_ENV`), or add a
      wrapper pass-through first. Expected marker depends on install state:
      `first_install_stopped` if no prior binary exists, `rollback=restored`
      if one does. Confirm non-zero exit, the expected marker, and that
      forwarding resumes after a subsequent successful deploy.
- [ ] 2.8 Check off the corresponding unchecked items in
      `openspec/changes/cloud-shell-deploy/tasks.md` with evidence links.

## 3. Production migration (only after Phase 2 passes)

- [ ] 3.1 Obtain explicit operator approval for production migration
      (separate from production deploy approval).
- [ ] 3.2 Write `deploy/migrate-production-contract.sh` per `design.md`
      and test it locally with stubbed `systemctl`/`sudo` (harness tests,
      no VM access). Cover: already-migrated refusal, missing/unreadable
      backup refusal, `sudo -n` failure, legacy-key refusal, checkpoint
      preservation, no service start/stop, and the restore procedure.
- [ ] 3.3 On `portfolio-manager-rust`, back up the current unit and
      EnvironmentFile to `/root/snap-migration-backups/<UTC-timestamp>/`
      (root-owned `0700`) with `SHA256SUMS`; verify each backup by
      re-reading it with a privileged snapshot and comparing digests
      before proceeding. Record filenames and digests only.
- [ ] 3.4 Create `/opt/snap`, `/run/lock/snap-deploy`, and `/etc/snap` if
      absent with `sudo -n install -d -o root -g root -m 0755` (idempotent;
      do not overwrite existing content; abort on a non-root-owned or
      group/other-writable lock dir).
- [ ] 3.5 Migrate the EnvironmentFile to `/etc/snap/env` per `design.md` §3:
      root-owned mode `0600`, six canonical keys, `SOURCE_PATHS`,
      `CHECKPOINT_PATH`, `STARTUP_POLICY`, and `GCL_PROJECT_ID` carried
      over, `GCL_LOG_NAME=titan-trader-diagnostics`. Print key names only.
- [ ] 3.6 Rewrite only `ExecStart`, `EnvironmentFile`, `KillSignal`, and
      `TimeoutStopSec` in the unit (preserving `User`/`Group`/`Restart`/
      `After`/`WantedBy`), then `systemctl daemon-reload`. Do not start/stop
      the service in this step.
- [ ] 3.7 Verify the checkpoint file still exists at its recorded path and
      its mtime/size are unchanged by the migration.
- [ ] 3.8 Run `--preflight-only` for production from Cloud Shell; all
      checks must pass. Save diagnostic output as evidence. Expect
      `systemctl show` to reflect the new unit while the running process
      still executes `/usr/local/bin/snap-log-forwarder` until the first
      live deploy.
- [ ] 3.9 Run `make deploy-cloud-shell SHA=<full-merged-sha> ENVIRONMENT=production DRY_RUN_ONLY=1`
      (dry-run is exempt from `CONFIRM_PRODUCTION` per task 1.4). Confirm
      no binary, service, or config change.

## 4. Production acceptance (separate approval)

- [ ] 4.1 Obtain explicit operator production approval.
- [ ] 4.2 Live production deploy:
      `make deploy-cloud-shell SHA=<full-merged-sha> ENVIRONMENT=production CONFIRM_PRODUCTION=1`
      and type `DEPLOY` at the prompt.
- [ ] 4.3 Require all six wrapper steps, `/proc/<MainPID>/exe` digest
      matching the manifest, a fresh `titan-trader-diagnostics` record, and
      checkpoint meta that changed between the pre-deploy capture and the
      post-deploy verification.
- [ ] 4.4 Confirm the evidence bundle was uploaded and contains the
      preflight diagnostic, deploy log, and verification results.
- [ ] 4.5 Record the accepted production SHA and evidence path in
      `openspec/changes/cloud-shell-deploy/tasks.md`.

## 5. Close-out

- [ ] 5.1 Run `openspec validate provision-cloud-shell-runtime-contract --strict --no-interactive`.
- [ ] 5.2 Add `deploy/migrate-production-contract.sh` to the `Makefile`
      `deploy-lint` script list and re-run `make deploy-lint`.
- [ ] 5.3 Update `docs/deploy-runbook.md` and `HANDOFF.md` with the
      provisioning/migration sequence and the accepted SHAs.
- [ ] 5.4 Archive this change only after Phases 2 and 4 are evidenced.
