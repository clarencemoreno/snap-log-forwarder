# snap-log-forwarder handoff for the incoming local LLM

This document gives a new assistant enough project context to continue the
remaining engineering and deployment work without relying on chat history.

**Repository snapshot:** stale — last refreshed at `50a8a68` (PR #30,
2026-12-24). **Do not use as current state.** PR #62 merged as
`0a8b0aa` (head `1b41179`, 2026-12-29); its follow-up is on
`fix/pr62-followup-is-enabled` based on `main`. Fetch `origin/main`
and the current PR head before acting.
Tasks 2.6/2.7 are checked in `tasks.md` (Dec 26 evidence); always fetch
and check the current `main` and current PR heads before acting;
several reviews in this project were invalidated by later pushes. The authoritative task list is
`openspec/changes/provision-cloud-shell-runtime-contract/tasks.md`.

**State at this snapshot:** PRs #1–#30 are merged (PR #27 was never
opened); no open PRs on `main` (this docs PR is open against it). The repo has no GitHub Actions workflow or normal CI checks —
treat author-reported test totals in PR comments as claims for that
SHA, not as CI status. Run/check the current revision before relying
on a number.

**Current work:** the `provision-cloud-shell-runtime-contract`
OpenSpec change. Phase 1 (preflight diagnostics) is complete
(PR #28, `cf3a9d7`). Tasks 2.6 and 2.7 are checked in
`tasks.md` with Dec 26 evidence (live staging deploy SHA
`d229529f…` / canary SHA `74655ed5…`); 2.8 (forced health-failure drill) has not run. PR #62 merged (`0a8b0aa`); its follow-up enables the unit only on a healthy install,
requires `is-enabled` + `KNOWN_GOOD_SHA256` baseline-digest match
before the drill, and restores the exact prior enable state on
rollback. Task 2.9 (cold-stop/start acceptance) is also unchecked
and still pending after 2.8. Production has not been migrated.
Production has not been migrated. See
`openspec/changes/provision-cloud-shell-runtime-contract/tasks.md`
for the authoritative task list and
`openspec/changes/provision-cloud-shell-runtime-contract/evidence/phase2.md` for the (session-record-only) Phase 2 notes.

## Mission and design intent

Snap Log Forwarder tails Titan-Trader diagnostic JSONL files and sends complete
records to Google Cloud Logging. Its operational goal is low-overhead,
restart-safe delivery that can be deployed and recovered by an operator without
putting long-lived VM credentials in GitHub or duplicating installer logic in
multiple wrappers.

The main design choices are:

- Each source has its own byte-offset checkpoint. Advance it only after the
  sink acknowledges a batch. Delivery is at least once, so a crash between
  cloud acceptance and checkpoint persistence can replay records.
- Incomplete final JSONL lines wait for a newline. Invalid complete lines are
  warned about and skipped. File replacement/truncation is handled per source.
- GCP credentials come from the configured adapter chain; on GCE the intended
  normal path is the attached instance identity and metadata token endpoint.
  Never check in or print tokens, credential JSON, or `/etc/snap/env` values.
- Deploy only a full SHA already merged into `main`. The deploy script enforces
  this ancestry gate. For amd64 targets, build an amd64 artifact; an Apple
  Silicon local build is arm64 and cannot be installed on the x86-64 VMs.
- `install.sh` owns the transaction: canonical-path lock, checksum gate, SIGINT
  drain, prepare-before-stop, atomic swap, health check, rollback, and explicit
  success/unknown markers. Wrappers should call it through `deploy.sh`, not
  reimplement any of those steps.
- GitHub Actions deployment remains deferred. PR #14 recorded the alternatives;
  PR #15 added an operator-run Cloud Shell path using the user's GCP identity,
  explicit production confirmation, and durable evidence storage.

## Environments and vocabulary

The Cloud Shell wrapper maps `staging` to `titan-compiler-vm` and
`production` to `portfolio-manager-rust` (see `deploy/cloud-shell-deploy.sh`).
The compiler VM historically served as the amd64 builder and is also the
staging runtime target. Cloud Shell now builds the selected merged SHA from a
clean archive on an x86-64 Linux host, then deploys to the selected VM. Do not
confuse the **build/orchestration host** with the **runtime target** when
following older runbook text. **Binding rule (Phase 2.0):** the builder is
the invoking host (Google Cloud Shell); `titan-compiler-vm` is the staging
target only. Never create new VMs. All VM access is IAP-tunnel only
(`gcloud compute start-iap-tunnel`); direct SSH is firewalled off.
Provision only via reviewed scripts (`deploy/provision.sh`) — no ad-hoc
`apt`/`rustup` on the box. Any use of `titan-compiler-vm` (staging
only) must end with the VM verified `TERMINATED` (the 900s auto-stop
timer is the backstop; `finish()` does not yet verify `TERMINATED` —
task 2.5d). Production (`portfolio-manager-rust`) is the opposite:
the VM stays `RUNNING` — the service itself is intentionally stopped
and restarted by `deploy/install.sh`; only the VM must never be
stopped as part of a deploy.

Defaults (PR #22, in both the `Makefile` and the wrapper):

- `GCP_PROJECT=portfolio-manager-485109`, `GCP_ZONE=us-central1-a`
- `STAGING_INSTANCE=titan-compiler-vm`, `PRODUCTION_INSTANCE=portfolio-manager-rust`
- Evidence bucket default (PR #20, `Makefile` only):
  `SNAP_DEPLOY_EVIDENCE_BUCKET=titan-project-10122026-snap-deploy-evidence`.
  The wrapper itself still requires the variable for a live deploy; the
  `Makefile` exports its default. Override it explicitly if a different
  approved bucket is needed.

Environment-specific runtime contract (PR #17, aligned with
`deploy/provision.sh` for staging):

| Environment | Service | Install path | EnvironmentFile | Cloud Logging log |
| --- | --- | --- | --- | --- |
| staging | `snap-log-forwarder-staging` | `/opt/snap-staging` | `/etc/default/snap-log-forwarder-staging` | `snap-log-forwarder-staging` |
| production | `snap-log-forwarder` | `/opt/snap` | `/etc/snap/env` | `titan-trader-diagnostics` |

The wrapper preflights the unit's `EnvironmentFiles` (must include the
selected file), `ExecStart`, `KillSignal` (SIGINT), stop timeout, install
directory, and lock directory before building. Overrides
(`SERVICE_NAME`, `INSTALL_DIR`, `ENV_FILE`, `GCL_LOG_NAME`) must stay
consistent with the selected systemd unit.

Staging VM lifecycle: live staging must acquire the shared Titan-Infra
compiler VM reservation before changing VM state. Set
`COMPILER_VM_RESERVATION_HELPER` to the reviewed Titan-Infra
`scripts/compiler_vm_reservation.py`. A true dry run never starts or
stops the VM or schedules a timer; remote preflight requires an already
running VM. Live staging refuses a running VM, retains its watchdog,
and stops its own VM before releasing the reservation. Failed/unknown
outcomes retain the reservation for operator reconciliation.

The production rollout has not been accepted, and the Cloud Shell path has
not yet been run end-to-end against staging. Earlier staging evidence proves
the direct deploy path and rollback mechanics; it does not authorize a
production deployment or prove the Cloud Shell wrapper end to end.

## What is already on `main`

### Application

- JSONL ingestion, per-source tracking, batching, retries, GCL payload mapping,
  and provider-neutral sink interfaces.
- GCE metadata token acquisition uses GET with the required metadata header
  (PR #10, commit `7222f31`).
- Rust unit and local E2E simulations exist. The GCL E2E uses local fake
  services and does not require Google credentials.

### Deployment path

- PR #9 merged the IAP-aware transport, prebuilt target-architecture artifact
  mode, manifest checks, strict ELF executable/PIE checks, lock/marker rules,
  and installer rollback flow. The merged mainline is the source of truth; old
  PR #9 review comments refer to historical heads.
- `deploy/cloud-shell-deploy.sh` (PR #15) is on main, hardened since:
  - PR #17 aligned the staging runtime contract (service, install dir,
    EnvironmentFile, log name) with `deploy/provision.sh`.
  - PR #18 added `deploy/setup-cloud-shell.sh` (idempotent dependency
    bootstrap: shellcheck/git/file/curl/coreutils/tar, Rust via rustup;
    `gcloud` expected from Cloud Shell) and the `make cloud-shell-setup`
    target. `make deploy-cloud-shell*` runs it first.
  - PR #19 added `make deploy-cloud-shell-staging-main` and
    `make deploy-cloud-shell-production-main`, which resolve `origin/main`
    themselves (no `SHA`/`ENVIRONMENT` arguments).
  - PR #20 set the default evidence bucket in the `Makefile`.
  - PR #21 added staging VM start/auto-stop lifecycle; PR #23 clears stale
    termination schedules before starting a stopped staging VM.
  - PR #22 set the GCP project/zone defaults.
- `deploy/provision.sh` (PR #12, merged `d6cb19b`) is now on main. It is the
  idempotent staging provisioner: creates the lock dir, install/state dirs,
  EnvironmentFile skeleton (root-owned mode `0600`, no secret values, six
  expected keys — `SINK_PROVIDER=gcp`, `SOURCE_PATHS`, `GCL_PROJECT_ID`,
  `GCL_LOG_NAME`, `CHECKPOINT_PATH`, `STARTUP_POLICY=backfill`), and the
  systemd unit (only if absent; never started). `GCL_PROJECT_ID` is required
  and has no default. It never clobbers an existing EnvironmentFile.
- Production requires `CONFIRM_PRODUCTION=1` plus an interactive `DEPLOY`
  response. No service-account JSON key belongs in this flow.
- The direct staging run in `openspec/changes/compiler-vm-deploy/tasks.md`
  records SHA `fb71e2996df8c3e0a35c8eeccffb1a7f0c955e63`, artifact digest,
  successful health check/log/checkpoint observations, and a forced health
  failure that returned `rollback=restored`. The old and failing artifacts had
  identical digests, so the drill proved restoration mechanics rather than a
  rollback between distinct versions. The compiler VM was verified terminated.
- The destructive real-Linux integration suite ran once on Lima/Debian 13
  aarch64: 34 passed, 0 failed, 2 skipped. OpenSpec task 3.2 remains unchecked
  pending amd64 evidence or explicit acceptance of the aarch64 run.

## Merged since the previous handoff (PR #16)

| PR | Merge | What it changed |
|---|---|---|
| #12 | `d6cb19b` | Staging provisioner (`deploy/provision.sh`) + GCP sink EnvironmentFile contract. |
| #16 | `df0cb77` | This handoff document (previous version). |
| #17 | `3e29cf8` | Cloud Shell staging runtime contract aligned with `provision.sh`. |
| #18 | `aa6302d` | Cloud Shell dependency bootstrap (`deploy/setup-cloud-shell.sh`). |
| #19 | `1feee4e` | `origin/main` convenience targets: `deploy-cloud-shell-staging-main`, `deploy-cloud-shell-production-main`. |
| #20 | `b3be684` | Default evidence bucket in the `Makefile`. |
| #21 | `49c1fd6` | Staging VM lifecycle: start if stopped, auto-stop timer, stop-on-failure. |
| #22 | `9565e15` | GCP project/zone defaults (`portfolio-manager-485109`, `us-central1-a`). |
| #23 | `f5514b8` | Clear stale GCE termination schedule before starting staging VM. |
| #3 | `d17465a` | Docs only: retain GCE metadata GET guidance. Its metadata fix was already merged via #10; no duplicate fix remains. |
| #28 | `cf3a9d7` | Phase 1: preflight diagnostics / `--preflight-only` (non-mutating runtime-contract checks). |
| #29 | `be52d9e` | `remote_run` ssh-failure fix (guarded exit-code capture + `FAKE_SSH_FAIL` regression test). |
| #30 | `50a8a68` | Phase 2 OpenSpec reconciliation: single-host/IAP/shutdown rules, `evidence/phase2.md`, deploy SHA re-pinned to `be52d9e`. |

## Remaining work, in order

1. **Phase 2 evidence re-runs.** Tasks 2.1–2.5 were run but their
   output was not retained, so they are unchecked. Re-run each inside
   an owned reservation session and save sanitized output or GCS
   bundle paths under
   `openspec/changes/provision-cloud-shell-runtime-contract/evidence/`.
   Capture the 0.3a post-provisioning baseline first (0.3 itself was
   missed before provisioning — exception recorded in tasks.md).
   Then fix 2.5b (already-`RUNNING` gap: live wrapper dies at
   `cloud-shell-deploy.sh:336-338` before arming the timer) and 2.5d
   (`finish()` must verify `TERMINATED`), with tests.
2. **Run the Cloud Shell staging path end-to-end (2.6) — DONE** (Dec 26 evidence, SHA `d229529f…`; see tasks.md). First stop
   the VM and confirm `TERMINATED` with no termination schedule, then
   release the reservation. Live staging trial only, staging target
   and isolated configuration, all six wrapper steps. Require: the
   running `/proc/<MainPID>/exe` digest matches the manifest and the
   checkpoint meta changes. Save the Cloud Shell evidence bundle.
3. **Forced health-failure drill (2.8).** Require: `.prev` matches the
   pre-deploy digest; a forced health failure exits nonzero, records
   `rollback=restored`, restores the old digest, and resumes
   forwarding. Investigate an unknown outcome before retrying.
4. **Production stays gated.** Before any production rollout, complete
   the Cloud Shell staging acceptance first; confirm amd64/target
   evidence and the exact production config (actual baseline:
   `/usr/local/bin`, `/etc/default/snap-log-forwarder`,
   `TimeoutStopUSec=45s` — see
   `openspec/changes/provision-cloud-shell-runtime-contract/evidence/phase0.md`); validate actual
   IAP failure behavior, application health beyond `systemctl
   is-active`, least-privilege lock/sudo access, and rollback across
   distinct binaries. Obtain explicit user production approval.
5. **Close task 3.2.** Repeat the integration suite on an amd64
   target, or record an explicit operator decision to accept the
   aarch64 evidence.
6. **Deferred work:** compiler-VM nightly prebuild timer (task 2.1 in
   the compiler deployment change) is explicitly optional/deferred. Do
   not make the opt-in Debian integration suite a per-change test; run
   it selectively on its dedicated Debian VM. The other OpenSpec
   changes (`gcl-e2e-log-push-simulation`, `typed-error-classification`)
   still have open tasks — check
   `openspec validate <change> --strict --no-interactive` before
   touching them; they are not deploy-path blockers.

## Relevant file map

### Runtime code

- `src/main.rs` — process startup, configuration, source/sink assembly, signal
  handling.
- `src/config.rs` — environment/config parsing and defaults.
- `src/watcher.rs`, `src/processor.rs`, `src/sender.rs` — file watching,
  complete-line processing, batching/send path.
- `src/fs.rs` — file identity/rotation and filesystem behavior.
- `src/gcl.rs`, `src/gcl/auth.rs` — Cloud Logging API mapping, HTTP behavior,
  metadata and other token sources.
- `src/traits.rs`, `src/error.rs` — test seams and typed error handling.
- `tests/e2e.rs`, `tests/gcl_e2e.rs`, `tests/common/` — local E2E and mock
  support.

### Deployment and tests

- `deploy/deploy.sh` — exact merged-SHA gate, build or prebuilt verification,
  local snapshot, transport, audit/marker parsing, staging cleanup.
- `deploy/install.sh` — remote lock, unit preconditions, drain, prepare/swap,
  health/rollback transaction.
- `deploy/make-build-manifest.sh` — target architecture/build provenance
  manifest.
- `deploy/cloud-shell-deploy.sh` — current staging/production orchestrator
  (includes staging VM lifecycle and auto-stop).
- `deploy/setup-cloud-shell.sh` — idempotent Cloud Shell dependency bootstrap.
- `deploy/provision.sh` — staging provisioner (on main since PR #12).
- `deploy/tests/run_tests.sh` — stubbed deploy/install harness.
- `deploy/tests/test_cloud_shell_deploy.sh` — wrapper unit/harness coverage.
- `deploy/tests/integration.sh` — opt-in destructive real-Linux suite; never
  run against staging or production.
- `Makefile` — canonical manual commands; integration suite is a separate
  opt-in target.

### Specs and operations docs

- `docs/deploy-runbook.md` — operator procedure, dry-run/live/acceptance and
  failure playbook; refreshed 2026-12-24 (status, preflight-only,
  production baseline).
- `openspec/changes/provision-cloud-shell-runtime-contract/{proposal.md,design.md,tasks.md,evidence/}` — current deploy-path work; tasks.md is authoritative.
- `openspec/changes/compiler-vm-deploy/{proposal.md,design.md,tasks.md}` and
  `.../specs/deployment-workflow/spec.md` — deployment decision, requirements,
  and evidence/tasks.
- `openspec/changes/cloud-shell-deploy/{proposal.md,tasks.md,specs/...}` — Cloud
  Shell design and incomplete live-validation tasks.
- `openspec/changes/gcl-e2e-log-push-simulation/` — original GCL behavior and
  simulation requirements.
- `README.md` — product config, delivery semantics, run/test commands.
- `docs/archive/requirements.md` and
  `docs/archive/tasks-initial-implementation.md` are legacy context;
  prefer current OpenSpec files for active deployment requirements.

## Commands and guardrails for the successor

Read current PR comments and latest `main` before changing anything. Run normal
local suites when code changes are ready:

```bash
make test
make test-deploy
make deploy-lint
make test-cloud-shell-deploy
openspec validate compiler-vm-deploy --strict --no-interactive
```

`make test-deploy-integration` is optional and destructive; only run it on the
dedicated Debian test VM with `RUN_INTEGRATION=1`, never the compiler/staging or
production VM. The documented 512 MiB/2-vCPU VM is a low-memory starting point,
not the proven configuration; the recorded Lima run used 1 GiB on aarch64.
`make run-real-gcl` writes to real Cloud Logging and needs deliberate project,
source, checkpoint, and log-name selection. Do not run it as a routine check.

Use `make deploy-cloud-shell ... DRY_RUN_ONLY=1` before any live staging call.
The provenance guard rejects unmerged SHAs. A PR head is not a deployable
artifact SHA until merged. Preserve evidence, but never place secrets in this
handoff or a PR.

Reviews: Muse high, always in the background
(`hermes chat -q ... -m glimmer_1_5 --provider custom:muse-inference
--reasoning high -Q`, `terminal(background=true, notify=true)`, log to
`/tmp/muse-review-<pr>.log`). Never merge before review findings are
addressed. `delegate_task` cannot pin a model/reasoning per child.
