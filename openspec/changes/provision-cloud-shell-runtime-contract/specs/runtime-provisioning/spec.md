## ADDED Requirements

### Requirement: Runtime Contract Provisioning

The project SHALL provide an idempotent, non-clobbering way to create the
environment-specific runtime contract that Cloud Shell preflight requires:
install directory, lock directory, EnvironmentFile, and systemd unit.

#### Scenario: Staging provisioning creates the contract without starting the service

- **WHEN** `deploy/provision.sh` runs on a fresh staging VM with an explicit
  `GCL_PROJECT_ID`
- **THEN** it creates `/opt/snap-staging`, `/run/lock/snap-deploy`, a
  root-owned mode `0600` EnvironmentFile with the six canonical keys, and
  the `snap-log-forwarder-staging` unit
- **AND** it does not start the service

#### Scenario: Provisioning never clobbers existing state

- **WHEN** provisioning runs against an existing EnvironmentFile or unit
- **THEN** it validates the existing file as data (never sourced) and refuses
  to overwrite it, printing key names only, never values

#### Scenario: Production migration is the exception, with backups

- **WHEN** the production migration runs on `portfolio-manager-rust`
- **THEN** it backs up the current unit and EnvironmentFile with checksums
  to a root-owned timestamped directory and verifies the backups by
  re-reading them before changing anything
- **AND** it preserves the existing checkpoint file and source configuration
- **AND** it does not start, stop, or restart the service
- **AND** it refuses to run if a backup is missing or unreadable

#### Scenario: Migration refuses an already-migrated target

- **WHEN** the production target already matches the Cloud Shell contract
- **THEN** the migration exits non-zero without modifying any file

#### Scenario: Migration seeds the new executable before publishing the unit

- **WHEN** the production migration rewrites the unit
- **THEN** it first verifies the running executable digest matches the
  on-disk legacy binary and seeds `/opt/snap/snap-log-forwarder` with a
  digest-verified copy of those exact bytes, refusing a conflicting target
- **AND** it never publishes a unit pointing to a missing executable

#### Scenario: Lock directory survives reboot

- **WHEN** either environment is provisioned or migrated
- **THEN** `/etc/tmpfiles.d/snap-deploy.conf` recreates
  `/run/lock/snap-deploy` root-owned mode `0755` on every boot
- **AND** strict preflight still passes after a cold stop/start

#### Scenario: Migration restores from backups on failure

- **WHEN** any migration step fails after the first mutation
- **THEN** the restore procedure restores the unit and EnvironmentFile from
  the backups, reloads systemd, and verifies the running process is still
  the pre-migration binary

### Requirement: Preflight Diagnostics

The Cloud Shell wrapper SHALL be able to report, read-only, exactly which
preflight checks pass or fail.

#### Scenario: Preflight-only mode changes nothing

- **WHEN** an operator runs the wrapper with `--preflight-only`
- **THEN** it prints one pass/fail line per check with the actual value
- **AND** it performs no build, transfer, VM start, auto-stop scheduling,
  or config change
- **AND** it exits non-zero if any check fails

#### Scenario: Preflight failures are diagnosable from evidence

- **WHEN** a live or dry-run deploy fails at preflight
- **THEN** the uploaded evidence bundle includes the per-check diagnostic
  output, not only a generic failure message

#### Scenario: Dry-run and preflight-only are exempt from production confirmation

- **WHEN** the selected environment is production and the run is a dry-run
  or `--preflight-only`
- **THEN** `--confirm-production` is not required
- **WHEN** the selected environment is production and the run is live
- **THEN** `--confirm-production` and the interactive `DEPLOY` confirmation
  are both required

#### Scenario: Checkpoint advancement is compared before and after

- **WHEN** a live deploy completes
- **THEN** the pre-deploy and post-deploy `CHECKPOINT_PATH` size/mtime are
  both recorded in evidence and compared
- **AND** migration verifies checkpoint identity and monotonic progress,
  not strict mtime equality, because the old forwarder may advance it

#### Scenario: Canary proves exact delivery

- **WHEN** the running PID digest matches the manifest
- **THEN** a uniquely identified synthetic JSONL record is appended through
  an approved watched source and its exact ID is found in the expected
  project/log/source with bounded polling
- **AND** the relevant source checkpoint offset reaches or passes the
  canary's end position
- **AND** a log newer than `DEPLOYED_AT` or a checkpoint size/mtime change
  alone is not accepted as proof

### Requirement: Staging Acceptance Gates Production

Production migration and deployment SHALL NOT proceed until staging has
passed the same provisioning and acceptance flow, including the
health-failure drill, and all mutating staging work SHALL run inside an
owned shared compiler-VM reservation session.

#### Scenario: Staging acceptance precedes production

- **WHEN** staging has passed `--preflight-only`, a `DRY_RUN_ONLY=1` run,
  a live deploy with digest and Cloud Logging verification, the canary
  delivery proof, and the health-failure drill with the expected marker
  for its install state
- **THEN** production migration may proceed with explicit approval
- **WHEN** staging has not passed those checks
- **THEN** production migration and deployment remain blocked

#### Scenario: Staging mutations require an owned reservation

- **WHEN** any staging mutation is requested (schedule clearing, VM start,
  provisioning, direct failure drill)
- **THEN** the reservation is acquired and ownership verified first, and
  `RUNNING`/`STOPPING` VMs owned by someone else are refused
- **AND** the VM is stopped and confirmed `TERMINATED` with no schedule
  before the reservation is released, retaining it on ambiguous cleanup
- **AND** dry-run and `--preflight-only` never start the VM or arm a timer
