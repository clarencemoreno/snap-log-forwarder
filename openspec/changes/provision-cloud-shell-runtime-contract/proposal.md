# Change: Provision the Cloud Shell Runtime Contract Before Deploying

## Why

On 2026-12-21, Cloud Shell deployments of merged SHA `f5514b87a4e0f043b027486ef7e26d6a53bf4a2e`
failed for both staging (`titan-compiler-vm`) and production
(`portfolio-manager-rust`). Both evidence bundles in
`gs://titan-project-10122026-snap-deploy-evidence/snap-log-forwarder/f5514b87…/`
record `outcome.txt: failure` and end at:

> `[1/6] Checking GCP/IAP access and runtime service preconditions…`
> `cloud-shell-deploy: remote preflight failed; runtime VM was not changed`

The preflight correctly refused to deploy because neither VM matched the
runtime contract that `deploy/cloud-shell-deploy.sh` requires. The remote
preflight (`cloud-shell-deploy.sh:302-319`) checks, under `set -eu`:
`ExecStart` path, `EnvironmentFiles` membership, install-dir and
`/run/lock/snap-deploy` existence, `KillSignal`, non-zero/non-infinity
`TimeoutStopUSec`, and `sudo -n test -w` on the install dir. The observed
production layout (2026-12-22) fails at least four of these:

| Check | Staging expects | Production expects | Observed on production |
|---|---|---|---|
| `ExecStart` path | `/opt/snap-staging/snap-log-forwarder` | `/opt/snap/snap-log-forwarder` | `/usr/local/bin/snap-log-forwarder` |
| `EnvironmentFile` | `/etc/default/snap-log-forwarder-staging` | `/etc/snap/env` | `/etc/default/snap-log-forwarder` |
| Install dir | `/opt/snap-staging` | `/opt/snap` | `/opt/snap` does not exist |
| `EnvironmentFile` parent | `/etc/default` | `/etc/snap` | `/etc/snap` does not exist |

(The Dec 3 binary age and last journal entry are context, not preflight
checks; `ActiveState` is captured by preflight but not validated — the
diagnostic mode in §3 reports it, the live gate is unchanged.)

`deploy/provision.sh` (PR #12) creates this contract for a fresh VM, but
cannot fix production as-is, and can make it worse:

- `provision.sh:62-63` refuses if the EnvironmentFile parent directory does
  not exist, so `/etc/snap/env` fails before any mutation.
- `provision.sh:247-270` creates a unit only if absent; production's unit
  exists with the old `ExecStart`, so verification at `:277-279` then fails.
- **Skeleton-poisoning risk:** if an operator manually creates `/etc/snap`
  and runs `provision.sh` with production overrides, `:196-243` would create
  a fresh skeleton with staging defaults (`STATE_DIR=/var/lib/snap-staging`,
  `GCL_LOG_NAME=snap-log-forwarder`, `:200-210`) instead of carrying over
  production `SOURCE_PATHS`, `CHECKPOINT_PATH`, and `STARTUP_POLICY`.

There is therefore no supported, auditable path from the legacy layout to
the Cloud Shell contract. This change adds that path. It does **not** change
application behavior, installer logic, or the strictness of the preflight
gate.

## What Changes

### 1. Staging provisioning (fresh contract, inside an owned reservation session)
- All mutating staging work runs inside an owned session using the merged
  shared compiler-VM reservation (`COMPILER_VM_RESERVATION_HELPER`, Titan-Infra
  `compiler_vm_reservation.py`, PR #25): acquire before clearing schedules,
  starting, provisioning, or running the direct failure drill; verify
  ownership before every mutation; stop and confirm `TERMINATED` with no
  schedule before release; retain the reservation on ambiguous/failing
  cleanup. Refuse `RUNNING`/`STOPPING` VMs owned by someone else.
- Document and script the staging sequence: run `deploy/provision.sh` on the
  VM with an explicit `GCL_PROJECT_ID`, verify the generated skeleton (it
  already sets `SINK_PROVIDER=gcp`, `GCL_LOG_NAME=snap-log-forwarder-staging`,
  `STARTUP_POLICY=backfill` — no manual edits unless a value is genuinely
  wrong), provision `/etc/tmpfiles.d/snap-deploy.conf` so
  `/run/lock/snap-deploy` is recreated on every boot, then run
  `--preflight-only` and the dry-run **inside the owned session** (the
  dry-run itself never starts the VM or arms a timer), then stop/release
  before the live wrapper acquires its own reservation.
- If staging has a pre-existing non-conforming EnvironmentFile or unit,
  `provision.sh` refuses to repair it: stop, back up, and decide explicitly
  (see `tasks.md` 2.2a) — never force the provisioner.

### 2. Production migration (legacy → contract, in place)
- Full design in `design.md` (this directory). In summary: back up the
  current unit and EnvironmentFile with checksums to a root-owned
  timestamped directory; create `/opt/snap` and `/etc/snap` root-owned
  mode `0755` if absent and provision `/etc/tmpfiles.d/snap-deploy.conf`
  so `/run/lock/snap-deploy` is recreated on every boot; migrate the
  EnvironmentFile to `/etc/snap/env` (root-owned, mode `0600`, six
  canonical keys, values carried over from the legacy file, never
  printed); seed `/opt/snap/snap-log-forwarder` with a digest-verified
  copy of the running legacy binary before publishing the unit (so a
  failed first deploy restores the prior binary); rewrite only
  `ExecStart`, `EnvironmentFile`, `KillSignal`, and `TimeoutStopSec` in
  the unit, preserving `User`/`Group`/`Restart`/`After`/`WantedBy` and
  any `ExecStart` arguments; then `systemctl daemon-reload`.
- The migration never starts, stops, or restarts the service, never deletes
  or resets the checkpoint, and refuses if the target already matches the
  contract, if a backup is missing/unreadable, or if `sudo -n` fails.
- A restore procedure (from the backups) is part of the design and is
  exercised in tests before any production run.
- After `daemon-reload`, `systemctl show` reflects the new unit while the
  running process still executes `/usr/local/bin/snap-log-forwarder` until
  the first live deploy — tasks 3.8/3.9 state this expectation explicitly.
- No binary is installed by the migration itself; the first live deploy
  after migration installs it through the existing `deploy.sh`/`install.sh`
  transaction.

### 3. Preflight diagnostics
- Refactor the remote preflight into a **non-aborting collector** that
  records each check's actual value and returns all results; the live gate
  uses the same collector and fails if any check fails (strictness
  preserved). Add a `--preflight-only` mode that prints one pass/fail line
  per check and exits non-zero on any failure.
- `--preflight-only` bypasses `start_staging_vm_if_needed` and
  `schedule_staging_auto_stop` entirely — no VM start, no timer, no build,
  no transfer, no config change. The dry-run likewise never starts the VM
  or arms a timer (merged PR #25: it requires an already-running VM, which
  the owned provisioning session provides). "VM unchanged" for dry-runs
  means no binary, service, or config change.
- Move evidence-directory initialization and the `finish` trap before the
  host/SHA/auth checks so early failures are captured in evidence too.
- Exempt `DRY_RUN_ONLY=1` and `--preflight-only` from the production
  `--confirm-production` gate (live production still requires it, plus the
  interactive `DEPLOY` prompt). Update the corresponding test.
- Record the pre-deploy `CHECKPOINT_PATH` size/mtime in evidence (via the
  diagnostic collector) so post-deploy acceptance can compare before/after
  instead of only printing the post-deploy value.

### 4. Acceptance
- Staging: dry-run passes, then a live staging deploy passes all six
  wrapper steps, `/proc/<MainPID>/exe` digest matches the manifest,
  checkpoint meta changes before→after, and a uniquely identified canary
  record is delivered to the expected project/log/source with its source
  checkpoint offset reaching or passing the canary's end position (a log
  newer than `DEPLOYED_AT` or a checkpoint size/mtime change alone is not
  sufficient), and a forced health failure produces the expected marker
  for the actual install state (`first_install_stopped` if no prior binary,
  `rollback=restored` if one exists).
- Production: migration + dry-run pass, then a live production deploy only
  with `CONFIRM_PRODUCTION=1` and interactive `DEPLOY`, with the same
  acceptance checks against `titan-trader-diagnostics`.
- Evidence bundles for every attempt (success and failure) are uploaded to
  the evidence bucket; failure bundles must include the preflight
  diagnostic output.

## Trust and Permission Boundaries

- No service-account JSON keys; operator GCP identity only.
- Migration runs on the target VM as the deploy operator with passwordless
  `sudo -n` only; it never prints EnvironmentFile values, tokens, or
  credential material (key names only, as `provision.sh` already does).
- Migration never starts, stops, or restarts the service except through the
  existing installer transaction after a successful dry-run.
- Checkpoints are never deleted or reset by this change.
- Production migration and production deploy require separate, explicit
  operator approvals.

## Decisions

- **D-1: Keep the preflight gate strict.** The Dec 21 failures were the gate
  working correctly. Fix the VMs, not the gate.
- **D-2: Staging first, production second.** No production migration until
  staging passes end-to-end with the same provisioning approach.
- **D-3: Migrate in place, preserve state.** Rebuilding the production VM
  from scratch is out of scope; checkpoint and source configuration carry
  over.
- **D-4: Diagnostics before mutation.** Every failure must be explainable
  from read-only output before any operator changes a VM.
- **D-5: Dry-run and preflight-only are not deployments.** They are exempt
  from `--confirm-production`; live production is not.

## Required Capabilities

### New Capabilities
- `runtime-provisioning`: idempotent creation/migration of the
  environment-specific runtime contract (install dir, lock dir,
  EnvironmentFile, systemd unit) that Cloud Shell preflight requires.

### Modified Capabilities
- `cloud-shell-deploy`: add a read-only `--preflight-only` diagnostic mode
  built on a non-aborting preflight collector; exempt dry-run/preflight-only
  from the production confirmation gate; record pre-deploy checkpoint meta
  in evidence.

## Acceptance

- A fresh staging VM passes `--preflight-only` after provisioning, with no
  live deploy having run.
- Production passes `--preflight-only` after migration, with the old unit
  and EnvironmentFile backed up and the checkpoint file untouched.
- `DRY_RUN_ONLY=1` passes for both environments after provisioning/migration.
- Live staging and (separately approved) live production deploys pass all
  six wrapper steps and record durable evidence.
- No secret value appears in terminal output, evidence, or this proposal.

## Impact

- **New/changed code**: `deploy/provision.sh` (only if a gap is found),
  a production migration script (`deploy/migrate-production-contract.sh`),
  a `--preflight-only` mode plus preflight-collector refactor in
  `deploy/cloud-shell-deploy.sh`, focused shell tests, `Makefile` lint list.
- **Documentation**: staging provisioning and production migration runbooks.
- **No application behavior change**: logging, checkpointing, credentials,
  and runtime semantics remain unchanged.
- **Rollout phase**: staging provisioning → staging acceptance → production
  migration → production acceptance.
