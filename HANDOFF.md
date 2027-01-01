# Snap Log Forwarder: Handoff

## Purpose

Snap is a Rust, low-overhead JSONL log forwarder. It tails append-only files,
tracks an acknowledged byte offset per source, batches complete records, and
delivers them to Google Cloud Logging. Delivery is at least once: a process
can replay a record if it crashes after cloud acceptance but before checkpoint
persistence. The repository also contains the deploy, provision, rollback,
reservation, evidence, and operator-run tooling for moving the binary onto
staging and production VMs.

This document records the current repository state and the context needed for
the next coding or review session. It is not a substitute for fetching the
latest `origin/main` or the current PR head.

## Current Repository State

- Repository: `clarencemoreno/snap-log-forwarder`
- Fetch `origin/main` and the current PR head before work; do not rely on this
  snapshot as the current revision.
- Staging live acceptance passed: SHA `db707d5e7470da28e127b80248e31359e85f3b8f`,
  exact canary/checkpoint evidence, rollback drill, and `TERMINATED` cleanup.
- Production live acceptance passed on SHA
  `20149d77143b66c9b6e6ce2f2ba4f005f213ba64`, evidence bundle
  `gs://titan-project-10122026-snap-deploy-evidence/snap-log-forwarder/20149d77143b66c9b6e6ce2f2ba4f005f213ba64/20261231T065012Z`.
- Production VM is `RUNNING`; `titan-compiler-vm` is `TERMINATED` until needed.
- Live Cloud Shell staging/quoting acceptance remains pending.
- Authoritative active contract:
  `openspec/changes/provision-cloud-shell-runtime-contract/tasks.md`
- Product entry point and build: Rust/Cargo
- Main deploy entry point:
  `make deploy-cloud-shell SHA=<merged-sha> ENVIRONMENT=<staging|production>`

## Recent Review and Pull Request Work

PR #67 and PR #68 were both reviewed in the preceding session and are now
merged on `main`.

### PR #67

- Title: `feat(make): make cold-start — 2.9 reserve/start/lock/preflight/stop/release`
- Head: `472aa29c516ebed406d78d92eb496b4a8cbfa2bd`
- Result: **MERGE**
- Added `make cold-start` for:
  1. reservation acquisition;
  2. staging VM start;
  3. `/run/lock/snap-deploy` recreation check;
  4. strict preflight;
  5. VM stop and `TERMINATED` verification;
  6. reservation release.

Relevant files:

- `Makefile`
- `deploy/phase2-rerun.sh`
- `openspec/changes/provision-cloud-shell-runtime-contract/tasks.md`

No merge blocker was introduced by PR #67.

### PR #68

- Title: `fix(deploy): heredoc stdin + printf %q positional args for remote commands (SC2140)`
- Issue: #66
- Final merged head: `bcacd1ccb7655c95e036525c431b34f4b2a4306c`
- Initial review result: **FIX**
- The final merge means the PR's subsequent fixes were incorporated. Do not
  reuse the initial review as a verdict on the merged commit.

The change replaced nested/interpolated remote command strings with quoted
heredoc scripts, SSH stdin to `bash -s --`, positional arguments, and
Bash `%q` at the remote-shell boundary. It also added the mandatory deploy
lint gate.

Relevant files:

- `.shellcheckrc`
- `Makefile`
- `deploy/cloud-shell-deploy.sh`
- `deploy/deploy.sh`
- `deploy/phase2-rerun.sh`
- `deploy/tests/run_tests.sh`
- `deploy/tests/test_cloud_shell_deploy.sh`

## Codebase Map

### Runtime

- `src/main.rs`: startup, configuration, source/sink assembly, signal handling.
- `src/config.rs`: environment parsing and defaults.
- `src/watcher.rs`: file watching and rotation.
- `src/processor.rs` and `src/sender.rs`: complete-line processing and batching.
- `src/fs.rs`: source identity and checkpoint behavior.
- `src/gcl.rs` and `src/gcl/auth.rs`: Cloud Logging mapping and authentication.
- `src/traits.rs` and `src/error.rs`: test seams and typed errors.
- `tests/e2e.rs`, `tests/gcl_e2e.rs`, `tests/common/`: local E2E coverage.

### Deployment

- `deploy/deploy.sh`: exact merged-SHA gate, build/prebuilt verification,
  transport, staging, audit markers, and rollback orchestration.
- `deploy/install.sh`: remote lock, preconditions, drain, prepare/swap,
  health check, and rollback transaction.
- `deploy/cloud-shell-deploy.sh`: staging/production IAP orchestrator,
  preflight, runtime verification, canary, evidence, and VM lifecycle.
- `deploy/provision.sh`: staging EnvironmentFile and tmpfiles contract.
- `deploy/phase2-rerun.sh`: operator evidence and Phase 2 re-run commands.
- `deploy/setup-cloud-shell.sh`: idempotent Cloud Shell bootstrap.
- `deploy/make-build-manifest.sh`: amd64 build provenance manifest.
- `deploy/tests/run_tests.sh`: direct deploy/install harness.
- `deploy/tests/test_cloud_shell_deploy.sh`: Cloud Shell wrapper harness.
- `deploy/tests/integration.sh`: destructive opt-in real-Linux suite.

### Specs and Operations

- `openspec/changes/provision-cloud-shell-runtime-contract/tasks.md`:
  authoritative deployment task state.
- `docs/deploy-runbook.md`: deploy operator procedure.
- `docs/manual-commands-runbook.md`: manual staging and Phase 2 commands.
- `openspec/changes/compiler-vm-deploy/`: compiler/staging deployment evidence.
- `openspec/changes/cloud-shell-deploy/`: Cloud Shell requirements and backlog.
- `README.md`: product, configuration, and make-command overview.

## Work Already Completed

- Rust forwarder implementation and local GCL E2E support.
- GCE metadata and credential adapter support.
- Exact-SHA and target-architecture deployment guards.
- ELF executable/PIE validation and prebuilt manifests.
- Atomic remote install, backup, health check, and rollback.
- IAP-only staging/production Cloud Shell orchestration.
- Staging provisioning, EnvironmentFile contract, and tmpfiles lock recreation.
- Staging VM reservation/lifecycle/`TERMINATED` verification.
- Phase 2.6 live staging deployment evidence.
- Phase 2.7 canary delivery evidence.
- Phase 2.9 cold-stop/start acceptance and `make cold-start`.
- PR #67 and PR #68 were reviewed and merged.

## Active PR and Issue Context

- PR #99: guard Mac compiler build with the shared Titan-Infra reservation.
- PR #100: arm/verify the independent GCE STOP cap before staging VM start.
- PR #104: granular one-line Cloud Shell staging live acceptance tasks.
- Issues #97 and #98 are the corresponding P1 lifecycle findings.
- PR #96 records Mac production live acceptance SHA
  `20149d77143b66c9b6e6ce2f2ba4f005f213ba64`.
- `titan-compiler-vm` is currently `TERMINATED`.

Do not start it for PR #99 or #100 implementation work; those branches pass
offline mocked tests only. Live acceptance requires explicit authorization.

## Next One-Line Cloud Shell Task

The Cloud Shell live staging target is:

```bash
make mvp-deploy PLATFORM=cloud-shell ENVIRONMENT=staging SHA=<full-40-hex-merged-sha> LIVE=1
```

Before running it:

1. Use the latest merged/main branch and exact SHA.
2. Confirm issue 97 and 98 protections are implemented and reviewed.
3. Confirm `titan-compiler-vm` is `TERMINATED`.
4. Acquire/verify the Snap reservation.
5. Verify the independent GCE STOP cap before start.
6. Build/test/validate the artifact, run preflight/dry-run, live deploy,
   canary/checkpoint verification, health drill, cleanup and evidence.

## Remaining Work

Use the current task file rather than this summary. It is now forward-only and
production staging/live evidence is already recorded.

Current priority:

1. Review PR #99 and PR #100. They are separate P1 fixes for issue 97
   (Mac builds must occur inside the shared-VM reservation) and issue 98
   (independent GCE STOP cap before staging start). Their implementation
   branches are tested offline; do not launch `titan-compiler-vm` until they
   are reviewed/merged and a live acceptance plan is explicitly authorized.
2. Review PR #104. It expands task 6.7 into a granular one-line Cloud Shell
   staging live-acceptance sequence.
3. Complete Cloud Shell production targets and consolidation tasks 6.4,
   7.1–7.6, and closeout 8.1–8.6.
4. Complete live Cloud Shell staging/quoting acceptance 6.7 only after:
   - the compiler VM is available;
   - issue 97 and 98 protections are implemented;
   - an owned shared reservation and independent STOP cap are verified;
   - exact SHA, canary, checkpoint, cleanup and evidence gates pass.
5. Production tasks 5.1–5.9 are complete for the approved Mac deployment.
   Future Cloud Shell production work remains a separate implementation,
   approval and acceptance task.
6. Before code/review work, re-fetch `origin/main` and every open PR head;
   later pushes invalidate earlier findings.

## Validation Guidance

Use the smallest relevant suite first:

```bash
make deploy-lint
make test-deploy
make test-cloud-shell-deploy
make test
```

There is no normal GitHub Actions deployment workflow in the snapshot described
by the repository handoff history. Run checks locally or on the intended
environment; do not treat author-reported totals as CI status.

Destructive and live commands require intent:

- `make test-deploy-integration` is opt-in and destructive; run only on the
  dedicated Debian test VM with `RUN_INTEGRATION=1`.
- `make run-real-gcl` writes real Cloud Logging records.
- Live staging deploys use an owned reservation and may stop the staging VM.
- Production deploys require `CONFIRM_PRODUCTION=1` and an interactive
  `DEPLOY` confirmation.
- `make deploy-cloud-shell ... DRY_RUN_ONLY=1` is the pre-live staging check.

## Deployment and Shell Guardrails

- Deploy only a full SHA already merged into `main`.
- Use IAP tunneling; do not publish SSH keys with `gcloud compute ssh/scp`.
- The staging target is `titan-compiler-vm`; production is
  `portfolio-manager-rust`.
- Never create a new VM for an ad hoc deploy.
- Staging starts/stops only under the owned reservation.
- Production must remain VM-running; only the service lifecycle is managed.
- Preserve `die()`, evidence logging, IAP cleanup, staging cleanup, result
  markers, and rollback semantics.
- For remote shell scripts:
  - pass scripts on stdin via quoted heredocs;
  - execute remote scripts with `bash -s --`;
  - pass remote values as positional arguments;
  - use `%q` at the remote-shell boundary;
  - use `set -euo pipefail` where strict remote pipeline behavior is required;
  - preserve verification exits `41-48` and canary discovery exit `32`.
- Never print or commit credential JSON, bearer tokens, or environment secrets.

## Reviewer Guidance

- Start with the full PR diff and inspect relevant surrounding code.
- Read issue #66 before reviewing quoting/deploy changes.
- Distinguish pre-existing failures from PR-introduced or PR-worsened blockers.
- Report blockers only: no style, nits, optional improvements, or speculative
  architecture suggestions.
- For a merge verdict, verify the PR head with lint/tests and compare it to the
  base where needed.
- Never merge, comment, or change PR state unless the user explicitly requests
  it.
