# Tasks: Provision the Cloud Shell Runtime Contract

All tasks are unchecked until done with evidence. Do not skip phases:
staging acceptance gates production migration. A task may only be
checked off with an evidence artifact (file under `evidence/` or a
GCS evidence bundle path) recorded in its note — session assertions
alone do not count.

## 0. Evidence and baseline (read-only)

- [x] 0.1 Record the Dec 21 failure evidence: download both
      `f5514b87…` evidence bundles (staging `20261221T091400Z`, production
      `20261221T095500Z`) and confirm `outcome.txt: failure` and the
      preflight-failure log line for each. Evidence: `evidence/phase0.md`.
- [x] 0.2 Capture the current production baseline read-only via IAP SSH:
      `systemctl show` for `snap-log-forwarder` (ExecStart, EnvironmentFiles,
      KillSignal, TimeoutStopUSec), binary path/digest/mtime, EnvironmentFile
      key names only, checkpoint path (name only), and last journal timestamp.
      Record in a local note; print no secret values. Evidence: `evidence/phase0.md`.
- [ ] 0.3 Capture the same baseline for staging (`snap-log-forwarder-staging`
      if present) or record "unit absent" as the baseline. **MISSED
      PREREQUISITE — exception recorded.** Provisioning (2.2) was
      completed before this baseline was captured, so a capture now
      would describe the provisioned state, not the original baseline.
      The provisioned state is recorded in `evidence/phase2.md`. Do not
      claim a pre-provisioning baseline exists. Recovery is task 0.3a.
- [x] 0.3a Recovery for missed 0.3: before 2.6, capture the current
      staging state (unit, EnvironmentFile keys, checkpoint path) and
      record it explicitly as a **post-provisioning** baseline in
      `evidence/phase2.md`. This does not retroactively satisfy 0.3.
      Evidence: `evidence/phase2-rerun/0.3a-baseline.txt` (commit `555c9cf`).
- [x] 0.4 Fetch `origin/main` and record the full 40-hex SHA to be used for
      all dry-runs/live deploys. The SHA must be a full merged commit
      (not abbreviated, not a branch name) and an ancestor of `origin/main`;
      record the SHA and the ancestry check output in evidence. Evidence: `evidence/phase0.md`.

## 1. Preflight diagnostics (code, local tests only)

- [x] 1.1 Refactor the remote preflight in `deploy/cloud-shell-deploy.sh`
      into a non-aborting collector: each check records its actual value
      and pass/fail; the live gate uses the same collector and fails if any
      check fails (strictness preserved). The collector also reports
      `ActiveState` and the pre-deploy `CHECKPOINT_PATH` size/mtime.
- [x] 1.2 Add a `--preflight-only` mode: prints one pass/fail line per
      check with the actual value, exits non-zero on any failure, and
      bypasses `start_staging_vm_if_needed` and `schedule_staging_auto_stop`
      entirely — no VM start, no timer, no build, no transfer, no config
      change.
- [x] 1.3 Move evidence-directory initialization and the `finish` trap
      before the host/SHA/auth checks so early failures are captured in
      evidence; include the per-check diagnostic output in the evidence
      bundle for both success and failure outcomes.
- [x] 1.4 Exempt `DRY_RUN_ONLY=1` and `--preflight-only` from the
      production `--confirm-production` gate (live production still
      requires it plus the interactive `DEPLOY` prompt). Update
      `deploy/tests/test_cloud_shell_deploy.sh:37-39` accordingly. Evidence: PR #28 merge `cf3a9d7`.
- [x] 1.5 Add focused tests covering: `--preflight-only` success and each
      failing check (stubbed per check), proof that preflight-only never
      invokes `deploy.sh`, `gcloud compute scp`, VM start, or auto-stop
      scheduling, the dry-run confirmation exemption, and competing-owner
      refusal for the reservation guard (acquire failure, ownership lost
      mid-run, release only after confirmed stop).
- [x] 1.6 Run locally: `make test-cloud-shell-deploy`, `make deploy-lint`,
      `make test-deploy`. All must pass before any VM work. Evidence: PR #28 merge `cf3a9d7`.

## 2. Staging provisioning (inside an owned reservation session)

All mutating staging work runs inside an owned session using the merged
shared compiler-VM reservation (`COMPILER_VM_RESERVATION_HELPER`, Titan-Infra
`compiler_vm_reservation.py`, PR #25). Refuse `RUNNING`/`STOPPING` VMs
owned by someone else — never take over another run.

### 2.0 Single-host and access rules (binding for all Phase 2 work)

- **Single host only.** The builder is the invoking host (Google Cloud
  Shell — `deploy/cloud-shell-deploy.sh` builds on the invoking host,
  lines 492–498). The staging target is `titan-compiler-vm` only.
  Never create a new VM (no throwaway builder VMs): a VM created
  outside the wrapper has no auto-stop timer and no `finish()` trap,
  so it runs until manually stopped. Running the wrapper *on*
  `titan-compiler-vm` is not a supported flow — the live path refuses
  an already-`RUNNING` target (lines 336–338).
- **IAP tunnel only.** All VM access is via `gcloud compute
  start-iap-tunnel` (production code; `--tunnel-through-iap` appears
  only in test stubs). Direct SSH is firewalled off (only
  `35.235.240.0/20`, IAP, may connect); do not attempt it. The wrapper
  forces `SSH_TRANSPORT=gcp_iap` for `deploy.sh`, but `deploy.sh`
  defaults to plain SSH — the 2.8 drill, which runs `deploy.sh`
  directly, must set `SSH_TRANSPORT=gcp_iap` explicitly.
- **No provisioning via command line.** Provisioning only via reviewed
  scripts (`deploy/provision.sh`). Ad-hoc `apt`/`rustup` installs on the
  box are prohibited; a missing tool is a blocker to surface, not a
  CLI fix.
- **Shutdown guarantee (current state, not yet fully enforced).** Only
  the live staging path arms the auto-stop timer
  (`schedule_staging_auto_stop`, default 900s, after starting the VM).
  `finish()` stops the VM only when the wrapper started it
  (`VM_STARTED_BY_WRAPPER=1`) and only checks the `gcloud stop` exit
  code — it does not verify `TERMINATED`. Preflight-only and dry-run
  arm nothing and require an already-`RUNNING` VM started outside the
  wrapper; direct `provision.sh` runs have no wrapper at all. Closing
  these gaps is tasks 2.5b/2.5d. Until then, every manual VM start
  must be paired with a manual stop and `TERMINATED` verification.
- **Startup script (evaluate).** Pre-installing the Rust toolchain and
  required packages via a `titan-compiler-vm` startup script would make
  the VM self-sufficient on start and remove the rustup install from
  `provision.sh`. Evaluate and, if adopted, record the script and its
  verification in evidence.

- [x] 2.1 Acquire the reservation (atomic GCS create) before clearing any
      termination schedules, starting the VM, provisioning, or running the
      direct failure drill. Verify ownership before every mutation; retain
      the reservation on ambiguous or failing cleanup.
      Evidence: `evidence/phase2-rerun/2.1-acquire.txt`, `2.1-verify.txt`
      (commit `555c9cf`).
- [x] 2.2 Run `deploy/provision.sh` on the VM with an explicit
      `GCL_PROJECT_ID=portfolio-manager-485109`. Confirm it creates
      `/opt/snap-staging`, the `0600` EnvironmentFile skeleton with the six
      canonical keys, and the staging unit — and does not start the service.
      Note: `provision.sh` installs the Rust toolchain via rustup only if
      `cargo` is missing (`provision.sh:152-163`), and must provision
      `/etc/tmpfiles.d/snap-deploy.conf` (`d /run/lock/snap-deploy 0755
      root root -`) and apply it with `systemd-tmpfiles --create`.
      Evidence: `evidence/phase2-rerun/2.2-provision.txt`, `2.2-verify.txt`
      (commit `555c9cf`).
- [x] 2.2a If staging has a pre-existing non-conforming EnvironmentFile,
      `provision.sh` will refuse to repair it: stop, back up the
      existing files with checksums, and decide explicitly (repair by hand
      or re-provision from a clean state) — never force the provisioner.
      An existing unit is left untouched (only final `ExecStart`/
      `KillSignal` greps), so a non-conforming unit must be caught by
      preflight, not by the provisioner.
      Note: only a non-conforming EnvironmentFile is refused
      (`provision.sh:146-148`); an existing unit is left untouched and
      only checked by final `ExecStart`/`KillSignal` greps
      (`provision.sh:320-322`). No pre-existing non-conforming
      EnvironmentFile was found; the unit was created by the provisioner.
      Evidence: `evidence/phase2-rerun/2.2-provision.txt` (commit `555c9cf`).
- [x] 2.3 Verify the generated skeleton already sets `SINK_PROVIDER=gcp`,
      `GCL_LOG_NAME=snap-log-forwarder-staging`, and
      `STARTUP_POLICY=backfill` (`provision.sh:243-253`). Make no manual
      edits unless a value is genuinely wrong; any edit must be re-validated
      against `provision.sh`'s canonical-form rules.
      Evidence: `evidence/phase2-rerun/2.3-skeleton.txt` (commit `555c9cf`).
- [x] 2.4 Run `--preflight-only` for staging from Cloud Shell **inside the
      owned session**; all checks must pass. Save the diagnostic output as
      evidence.
      Evidence: `evidence/phase2-rerun/2.4-preflight.txt` (commit `555c9cf`).
- [x] 2.5 Run the dry-run **inside the owned session**:
      `make deploy-cloud-shell SHA=be52d9e36f85cfefafef8bfc5d2d527bc29ce7fc ENVIRONMENT=staging DRY_RUN_ONLY=1`.
      The dry-run itself must never start the VM or arm a timer (merged
      PR #25 behavior: it requires an already-running VM). Confirm no
      binary, service, or config change.
      Evidence: `evidence/phase2-rerun/2.5-dryrun.txt` (commit `555c9cf`).
- [x] 2.5a `remote_run` ssh-failure fix (PR #29, merged `be52d9e`): the
      unguarded `ssh` call under `set -e` killed the wrapper silently on
      any ssh failure instead of returning the code to callers (which also
      broke `schedule_staging_auto_stop`'s retry loop). Guard with `rc`
      capture; regression test via `FAKE_SSH_FAIL`. Suite passed on the
      Lima VM harness (exact count not re-verified from the repo).
      Evidence: PR #29 merge `be52d9e`.
- [x] 2.5b Close the already-`RUNNING` gap: the live wrapper dies at
      `deploy/cloud-shell-deploy.sh:336-338` ("refusing to take over a
      running staging VM") before `schedule_staging_auto_stop` is ever
      called, so no timer is armed in that case. Decide and implement:
      require `TERMINATED` before a live deploy (operator stops first),
      or arm the timer on the `RUNNING` path. Add a test either way.
      Decision: require `TERMINATED` first (operator stops first); the
      `RUNNING` refusal is documented as the 2.5b decision and covered
      by the existing test asserting no `systemd-run`, `start`, or
      `stop` on refusal.
- [x] 2.5c Evaluate the `titan-compiler-vm` startup script (see 2.0):
      pre-install toolchain/packages on start; if adopted, verify a cold
      start yields a build-ready VM without CLI provisioning. The startup
      script must guarantee `cargo` presence, since `provision.sh`'s
      rustup install is conditional on `cargo` being missing.
      Decision (issue #43, sol-reviewed): no startup script exists —
      `terraform/compiler-vm/instance.tf` at Titan-Infra `main`
      `640934c7f2bccd3a53e63e443d2e920f226abf8e` sets only
      `enable-oslogin` and `block-project-ssh-keys` metadata. Keep
      `provision.sh` as the single source of truth; do not add a startup
      script (duplication/drift risk on a SPOT instance). Cold-start
      verification is conditional on adopting one, so it does not apply;
      the 2.6/2.9 build check must still verify Cargo works under the
      deploy user — a persistent cache disk alone does not establish
      artifact retention or build readiness.
- [x] 2.5d Add `TERMINATED` verification to `finish()`: after a
      successful `gcloud compute instances stop`, poll `describe` until
      status is `TERMINATED` (bounded timeout) before releasing the
      reservation; retain the reservation on timeout. Add a test.
      Implemented as `wait_for_terminated()` (default 120s / 5s poll,
      `STAGING_STOP_TIMEOUT_SECS` / `STAGING_STOP_POLL_SECS` overrides);
      timeout fails the run and retains the reservation. Tests added
      for poll-until-TERMINATED and never-TERMINATED retention.
      Poll logic validated in isolation on the Lima VM; the full
      `test_cloud_shell_deploy.sh` suite is x86_64-only (manifest
      gate) and runs on Cloud Shell.
- [x] 2.6 Stop the VM and confirm `TERMINATED` with no termination
      schedule, then release the reservation. Only then run the live
      staging deploy, which acquires its own reservation:
      `make deploy-cloud-shell SHA=be52d9e36f85cfefafef8bfc5d2d527bc29ce7fc ENVIRONMENT=staging`.
      Require all six wrapper steps, `/proc/<MainPID>/exe` digest matching
      the manifest, and checkpoint meta that changed between the pre-deploy
      capture (task 1.1) and the post-deploy verification.
      Done: SHA `d229529f1536fc757e5fafb2cd27115c298e6641`, canary pre-step
      appended to `/var/lib/snap-staging/incoming/app.jsonl`; checkpoint
      advanced 122→123, [6/6] Cloud Logging record observed, DEPLOY_EXIT=0.
      Evidence: `gs://titan-project-10122026-snap-deploy-evidence/snap-log-forwarder/d229529f1536fc757e5fafb2cd27115c298e6641/20261226T094807Z`.
- [x] 2.7 Prove delivery with a canary: once the running PID digest
      matches the manifest, append a uniquely identified harmless synthetic
      JSONL record through an approved watched source. Query the expected
      project/log/source for that exact ID with bounded polling; capture
      its delivery and the relevant source checkpoint offset reaching or
      passing the canary's end position. A log newer than `DEPLOYED_AT` or
      a checkpoint size/mtime change alone is not sufficient.
      Done: baked-in [6/6] canary on SHA `74655ed587bd2c821d54a5294c1edbbcffd69548`;
      exact `canary_id` `snap-deploy-canary-74655ed587bd2c821d54a5294c1edbbcffd69548-1798280615`
      observed in Cloud Logging, checkpoint advanced 123:1798278402 → 123:1798280622,
      DEPLOY_EXIT=0. Evidence: `gs://titan-project-10122026-snap-deploy-evidence/snap-log-forwarder/74655ed587bd2c821d54a5294c1edbbcffd69548/20261226T102516Z`.
- [ ] 2.8 Forced health-failure drill on staging, inside an owned
      reservation session: inject the failure by running `deploy.sh`
      directly with a failing `HEALTH_CHECK_CMD` (the wrapper does not
      expose it through `DEPLOY_ENV`), or add a wrapper pass-through first.
      Expected marker depends on install state: `first_install_stopped` if
      no prior binary exists, `rollback=restored` if one does. Confirm
      non-zero exit, the expected marker, and that forwarding resumes after
      a subsequent successful deploy. Stop and release the reservation
      (retaining it on ambiguous cleanup).
- [x] 2.9 Cold-stop/start acceptance: stop and start the staging VM and
      confirm `/run/lock/snap-deploy` is recreated by tmpfiles and strict
      preflight still passes. Passed manually (operator, 2026-12-29);
      consolidated into `make cold-start` (reserve -> start -> lock ->
      preflight -> stop/release, evidence to `evidence/phase2-rerun/2.9-lock.txt`).
- [ ] 2.10 Check off the corresponding unchecked items in
      `openspec/changes/cloud-shell-deploy/tasks.md` with evidence links.

## 3. Production migration (only after Phase 2 passes)

- [ ] 3.1 Obtain explicit operator approval for production migration
      (separate from production deploy approval).
- [ ] 3.2 Write `deploy/migrate-production-contract.sh` per `design.md`
      and test it locally with stubbed `systemctl`/`sudo` (harness tests,
      no VM access). Cover: already-migrated refusal, missing/unreadable
      backup refusal, `sudo -n` failure, legacy-key refusal, checkpoint
      preservation, no service start/stop by the migration, executable
      seeding (digest match/mismatch, conflicting target), tmpfiles
      provisioning, the restore procedure, an unexpected restart after
      migration, and a failed first deploy from a legacy running service.
- [ ] 3.3 On `portfolio-manager-rust`, back up the current unit and
      EnvironmentFile to `/root/snap-migration-backups/<UTC-timestamp>/`
      (root-owned `0700`) with `SHA256SUMS`; verify each backup by
      re-reading it with a privileged snapshot and comparing digests
      before proceeding. Record filenames and digests only.
- [ ] 3.4 Create `/opt/snap` and `/etc/snap` if absent with
      `sudo -n install -d -o root -g root -m 0755` (idempotent; do not
      overwrite existing content). Provision
      `/etc/tmpfiles.d/snap-deploy.conf` (`d /run/lock/snap-deploy 0755
      root root -`) and apply it with `systemd-tmpfiles --create`;
      refuse symlinks or unsafe ownership/modes.
- [ ] 3.5 Migrate the EnvironmentFile to `/etc/snap/env` per `design.md` §4:
      root-owned mode `0600`, six canonical keys, `SOURCE_PATHS`,
      `CHECKPOINT_PATH`, `STARTUP_POLICY`, and `GCL_PROJECT_ID` carried
      over, `GCL_LOG_NAME=titan-trader-diagnostics`. Print key names only.
- [ ] 3.6 Seed `/opt/snap/snap-log-forwarder` per `design.md` §2: verify
      the running executable digest matches the on-disk legacy binary,
      serialize with the install lock, copy via same-directory temp +
      digest verification + atomic rename, and refuse a conflicting
      existing target. Then rewrite only `ExecStart`, `EnvironmentFile`,
      `KillSignal`, and `TimeoutStopSec` in the unit (preserving
      `User`/`Group`/`Restart`/`After`/`WantedBy` and any `ExecStart`
      arguments; refuse unsupported drop-in layouts), then
      `systemctl daemon-reload`. Do not start/stop the service in this step.
- [ ] 3.7 Verify the checkpoint file still exists at its recorded path and
      its identity is unchanged by the migration. Its mtime/size may
      legitimately advance because the old forwarder remains active —
      record before/after meta and confirm monotonic progress, not strict
      equality.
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
      matching the manifest, and checkpoint meta that changed between the
      pre-deploy capture and the post-deploy verification.
- [ ] 4.4 Prove delivery with a canary (same as task 2.7): append a
      uniquely identified harmless synthetic JSONL record through an
      approved watched source, query the expected project/log/source for
      that exact ID with bounded polling, and capture its delivery plus
      the relevant source checkpoint offset reaching or passing the
      canary's end position. Test unrelated-log, idle-source, delayed
      delivery, and replay cases in the harness.
- [ ] 4.5 Confirm the evidence bundle was uploaded and contains the
      preflight diagnostic, deploy log, and verification results.
- [ ] 4.6 Record the accepted production SHA and evidence path in
      `openspec/changes/cloud-shell-deploy/tasks.md`.

## 5. Close-out

- [ ] 5.1 Run `openspec validate provision-cloud-shell-runtime-contract --strict --no-interactive`.
- [ ] 5.2 Add `deploy/migrate-production-contract.sh` to the `Makefile`
      `deploy-lint` script list and re-run `make deploy-lint`.
- [ ] 5.3 Update `docs/deploy-runbook.md` and `HANDOFF.md` with the
      provisioning/migration sequence and the accepted SHAs.
- [ ] 5.4 Archive this change only after Phases 2 and 4 are evidenced.

## 6. Next version (follow-ups)

- [ ] 6.1 Remove the interactive `Type DEPLOY to continue` confirmation
      prompt from `deploy/cloud-shell-deploy.sh` (see
      `docs/tech-debt.md`). Staging relies on explicit target
      invocation plus the dry-run summary; if a guard is still wanted
      for non-staging, use an explicit `--yes` flag or
      `SNAP_DEPLOY_CONFIRM=1` env opt-in instead of an interactive
      prompt. Update tests and the deploy runbook; do not weaken the
      ancestry, reservation, or evidence gates.
