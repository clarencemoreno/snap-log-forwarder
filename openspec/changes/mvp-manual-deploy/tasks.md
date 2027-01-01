# Tasks: Two-Iteration MVP Deployment

All tasks below are implementation specifications. This planning change only
records and separates the work; no live deployment or production mutation is
authorized by these tasks.

**Completion: 47/63 tasks (75%)**

**Completion: 40/63 tasks (63%)**

## 1. Shared Specification

- [x] 1.1 Define the explicit target map for local-Mac staging and production.
- [x] 1.2 Define the explicit target map for Cloud Shell staging and production.
- [x] 1.3 Define the exact-SHA provenance gate for every live path.
- [x] 1.4 Define Linux x86-64 artifact, checksum, manifest, and ELF validation
      for artifacts built only on `titan-compiler-vm`.
- [x] 1.5 Define IAP-only VM access and SSH key/user resolution.
- [x] 1.6 Define exact-ID canary and checkpoint advancement acceptance gates.
- [x] 1.7 Define success, failure, ambiguous, and abort cleanup semantics.
- [x] 1.8 Define production migration and live-deploy approvals as separate gates.

## 2. Iteration 1: Local Mac - Mini Make Targets

- [x] 2.1 Add a local-Mac host/tool preflight target.
- [x] 2.2 Add a staging preflight target.
- [x] 2.3 Add a staging dry-run target.
- [x] 2.4 Add a staging live-deploy target.
- [x] 2.5 Add a staging process-digest and canary/checkpoint verification target.
- [x] 2.6 Add a staging forced-health-failure rollback drill target.
- [ ] 2.7 Add a production preflight target.
- [x] 2.8 Add a production migration/dry-run target.
- [ ] 2.9 Add a production live-deploy target.
- [ ] 2.10 Add production process-digest and canary/checkpoint verification.
- [x] 2.11 Add staging and production cleanup/reconciliation targets.

## 3. Iteration 1: Local Mac - Consolidation

- [x] 3.1 Compose the staging mini targets into `mvp-mac-staging`.
- [ ] 3.2 Compose the Mac production mini targets into `mvp-mac-production`
      and the common dispatcher. Test read-only defaults, `LIVE=1` refusal
      without approvals, and unchanged staging behavior.
- [x] 3.3 Add a common `mvp-deploy` dispatcher with `PLATFORM=mac`.
- [x] 3.4 Require explicit `ENVIRONMENT=staging|production` and exact `SHA`.
- [x] 3.5 Document Mac build, IAP, approval, evidence, and cleanup procedures.
- [x] 3.6 Add focused shell tests for all Mac mini targets and refusal cases.
- [x] 3.7 Pass staging acceptance before production implementation is enabled.
      Evidence: `evidence/staging-live-4/4.4-4.9.txt`.

## 4. Iteration 1: Local Mac - Staging Acceptance

- [x] 4.1 Preflight `titan-compiler-vm` from the Mac.
      Evidence: `evidence/staging-acceptance-4/4.1-4.3.txt`.
- [x] 4.2 Build the selected merged SHA on `titan-compiler-vm` and validate it
      as Linux x86-64.
      Evidence: `evidence/staging-acceptance-4/4.1-4.3.txt`.
- [x] 4.3 Run staging dry-run with no runtime mutation.
      Evidence: `evidence/staging-acceptance-4/4.1-4.3.txt`.
- [x] 4.4 Run staging live deployment.
      Evidence: `evidence/staging-live-4/4.4-4.9.txt`.
- [x] 4.5 Verify process digest and exact canary delivery.
      Evidence: `evidence/staging-live-4/4.4-4.9.txt`.
- [x] 4.6 Verify pre/post checkpoint metadata changed.
      Evidence: `evidence/staging-live-4/4.4-4.9.txt`.
- [x] 4.7 Run and verify the forced health-failure rollback drill.
      Evidence: `evidence/staging-live-4/4.4-4.9.txt`.
- [x] 4.8 Stop the staging service and VM and verify `TERMINATED`.
      Evidence: `evidence/staging-live-4/4.4-4.9.txt`.
- [x] 4.9 Capture and review staging evidence before production work.
      Evidence: `evidence/staging-live-4/4.4-4.9.txt`.

## 5. Iteration 1: Local Mac - Production Acceptance

- [x] 5.1 Obtain explicit migration approval separately from deploy approval.
      Record SHA, VM, timestamp, operator, approval record, and migration scope.
- [x] 5.2 Capture and validate the legacy production baseline.
      Confirm `/usr/local/bin/snap-log-forwarder`,
      `/etc/default/snap-log-forwarder`, running digest
      `e5b0fce3c64aba66b4524bc4dbce1b4d3009e1333f5014ea0d1313d31c0a3604`,
      and checkpoint
      `/var/lib/snap-log-forwarder/checkpoints.json` before mutation.
- [x] 5.3 Implement and test the production migration in the Mac workflow.
      Preserve `User`, `Group`, `Restart`, `RestartSec`, `After`, `[Install]`,
      hardening directives, and supported unit directives. Refuse unmapped
      legacy keys, unsupported unit layouts, mismatched executable bytes,
      missing checkpoints, and failed baseline verification.
- [x] 5.4 Run production preflight and dry-run.
      Verify `/opt/snap/snap-log-forwarder`, `/etc/snap/env`,
      `/etc/tmpfiles.d/snap-deploy.conf`, lock directory, unit fields, and
      checkpoint metadata after migration; dry-run must change no binary,
      unit, EnvironmentFile, or checkpoint.
      Evidence: `evidence/production-5.4-5.9.txt`.
- [x] 5.5 Obtain explicit live-production approval.
      Record the exact SHA, migration record, dry-run result, operator,
      timestamp, VM, and evidence path separately from migration approval.
      Evidence: `evidence/production-5.4-5.9.txt`.
- [x] 5.6 Run production live deployment.
      Require `CONFIRM_PRODUCTION=1` and typed `DEPLOY` confirmation; leave
      `portfolio-manager-rust` running and use the existing installer transaction.
      Evidence: `evidence/production-5.4-5.9.txt`.
- [x] 5.7 Verify process digest, exact canary delivery, and checkpoint advancement.
      Require the running `/proc/<MainPID>/exe` digest to equal the manifest,
      exact Cloud Logging record delivery, and post-canary checkpoint progress.
      Evidence: `evidence/production-5.4-5.9.txt`.
- [x] 5.8 Confirm the production VM remains running.
      The service lifecycle may change, but GCE VM state must remain `RUNNING`.
      Evidence: `evidence/production-5.4-5.9.txt`.
- [x] 5.9 Preserve the accepted SHA and evidence path in repository records.
      Include baseline/digest references, preflight/dry-run evidence,
      live evidence, canary ID, checkpoint metadata, accepted SHA, and outcome state.
      Evidence: `evidence/production-5.4-5.9.txt`.

## 6. Iteration 2: Cloud Shell - Separate Implementation

- [x] 6.1 Add separate Cloud Shell setup/documentation files.
- [x] 6.2 Add separate Cloud Shell preflight and tool/bootstrap targets.
- [x] 6.3 Add separate staging mini targets for IAP and evidence handling.
- [x] 6.4 Add Cloud Shell production preflight, migration, dry-run and live
      targets using the proven Mac contract. Test both independent approvals,
      exact-SHA refusal and no-secret output with stubbed IAP. Migration is
      forward-only: capture the read-only baseline, never back up/restore, and
      never start or stop the service during migration.
- [x] 6.5 Do not copy local-Mac implementation wholesale; reuse reviewed behavior
  only through explicit shared helpers or documented contracts.
- [x] 6.6 Add focused Cloud Shell shell tests using stubs, no VM mutation.
- [ ] 6.7 Record Cloud Shell staging acceptance before Cloud Shell production
      work. Reuse existing evidence if it matches the required SHA and checks.
      Separately verify live quoting from both Mac and Cloud Shell: Make
      environment variables, Python argument-list subprocess calls, and nested
      remote shell `shlex.quote()`/positional values must remain inert.
      Test spaces, quotes, shell metacharacters, `$()` and backticks. Stub,
      unit and dispatcher tests do not close this acceptance gate.
      Live Mac evidence: `evidence/quoting-live-mac/5.4-quoting.txt`.
      Live Cloud Shell evidence: pending.

      Run the Cloud Shell acceptance as a separate, bounded operator session.
      The operator-facing entry is one Make command:
      `make mvp-deploy PLATFORM=cloud-shell ENVIRONMENT=staging SHA=<full-sha> LIVE=1`.
      The mini targets remain available for troubleshooting; they are not the
      normal acceptance sequence.

      Execute the session as follows:
      1. From an existing Cloud Shell checkout, fetch `origin/main` and confirm
         the checkout is clean on `main`.
      2. Select one full 40-lowercase-hex SHA already merged into `origin/main`;
         record the SHA and refuse branches, tags, uppercase, short SHAs or
         `origin/main` as the deploy SHA.
      3. Run `make mvp-cloud-shell-host-preflight` and confirm Linux, Git,
         Python, gcloud, IAP, SSH/SCP, key, OS Login user and evidence bucket
         prerequisites pass.
      4. Confirm `titan-compiler-vm` is `TERMINATED` and no other Snap/Trader
         owner holds the shared reservation.
      5. Acquire the exact Snap reservation with the reviewed
         Titan-Infra `compiler_vm_reservation.py`.
      6. Verify the app/run/generation/VM identity; do not continue on mismatch.
      7. Before VM start, set and read back an independent GCE STOP cap:
         bounded duration and `instanceTerminationAction=STOP`. No start is
         allowed if set or readback fails.
      8. Start `titan-compiler-vm` and retain the exact start operation ID.
      9. Wait for IAP SSH readiness with bounded retry; classify tunnel denial,
         tunnel exit, port-not-ready, SSH refusal and SSH auth separately.
      10. Run remote build/test/artifact preparation under a per-run directory.
         Clone the exact SHA, check HEAD, run tests/build, emit the manifest,
         copy the artifact and manifest locally, and validate ELF64/x86-64,
         SHA-256 and manifest SHA before transfer.
      11. Run `make mvp-cloud-shell-staging-preflight SHA=<full-sha>`.
         Require every preflight check to pass; stop on install-dir, lock-dir,
         ExecStart, EnvironmentFile, KillSignal, TimeoutStop, sudo or IAP failure.
      12. Run `make mvp-cloud-shell-staging-dry-run SHA=<full-sha>`.
         Confirm no VM start/stop, scheduling, binary, service, config or
         checkpoint mutation occurs.
      13. Run live Cloud Shell staging only if dry-run passes and the operator
         explicitly confirms `LIVE=1`/the staging live target. Keep the exact
         full SHA and artifact checksum in evidence.
      14. After deployment, verify systemd active/enabled, running
         `/proc/<MainPID>/exe` SHA-256 equals the manifest artifact, and
         checkpoint path/meta is available.
      15. Append one unique metacharacter-safe canary JSONL record to the approved
         watched source. Use one exact `canary_id` and bounded polling.
      16. Require exact project/log/source/payload match in Cloud Logging and
         changed, populated source checkpoint progress. A timestamp or
         checkpoint metadata alone is insufficient.
      17. Verify live quoting with benign values containing spaces, quotes,
         shell metacharacters, `$()` and backticks. Confirm Make environment
         exports, Python argument lists and nested remote shell quoting preserve
         values without substitution or extra commands.
      18. Run the forced health-failure drill in the same owned session.
         Record DRILL_EXIT, rollback marker, restored process digest, canary
         forwarding result and cleanup outcome.
      19. Stop `titan-compiler-vm`, poll until `TERMINATED`, verify no pending
         owned start, clear/read back termination and max-run-duration scheduling,
         then release the exact reservation run ID/generation.
      20. If IAP, SSH, build, start, deploy, canary, cleanup or scheduling is
         ambiguous, retain evidence and the lease/cap; do not claim success or
         retry blindly.
      21. Upload a sanitized evidence bundle containing the SHA, manifest,
         preflight/dry-run output, deploy log, process digest, canary ID,
         checkpoint before/after, quoting fixture, drill output, VM status,
         scheduling readback and reservation release result.

## 7. Iteration 2: Cloud Shell - Consolidation

- [x] 7.1 Compose Cloud Shell staging mini targets into `mvp-cloud-shell-staging`.
- [x] 7.2 Compose Cloud Shell production mini targets into
      `mvp-cloud-shell-production` and the common dispatcher. Test read-only
      defaults, separate approvals and failure propagation.
- [x] 7.3 Add a common `mvp-deploy` dispatcher with `PLATFORM=cloud-shell`.
- [x] 7.4 Ensure the Mac and Cloud Shell entry points share argument names,
      acceptance output, and refusal behavior.
- [x] 7.5 Document separate Cloud Shell setup and usage paths.
- [x] 7.6 Retain platform-specific Make targets for troubleshooting and isolation.

## 8. Iteration 2: Validation and Closeout

- [x] 8.1 Run local unit and shell test suites.
- [x] 8.2 Run strict OpenSpec validation for this change.
- [x] 8.3 Update the operator runbook with Mac-first and Cloud Shell-second steps.
- [x] 8.4 Update `HANDOFF.md` only after evidence-backed staging and production outcomes exist.
- [ ] 8.5 Archive this change only after both iteration acceptance criteria pass.
      Live Cloud Shell evidence, especially quoting, remains unresolved.
- [x] 8.6 Preserve unresolved Cloud Shell work in the separate Cloud Shell change
      rather than silently carrying it into the Mac MVP.
