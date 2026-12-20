## ADDED Requirements

### Requirement: Compiler-VM Deploy Path

Deployment to runtime VMs SHALL originate from the operator's build machine via `deploy.sh`, using one of two sanctioned routes: internal VPC SSH, or an Identity-Aware Proxy tunnel invoked by the `gcloud` CLI with the exact project, zone, and instance name and `--tunnel-through-iap` (no other IAP aliases or wildcard project resolution). No component hosted by a third-party CI service SHALL hold credentials capable of reaching the runtime VMs while GitHub Actions deployment is deferred.

#### Scenario: Deploy from merged SHA
- **WHEN** an operator runs `deploy.sh <sha>` for a SHA merged to `main`
- **THEN** the compiler VM checks out that SHA, runs the test suite, builds the release binary, and transfers it with a checksum to the runtime VM

#### Scenario: Unmerged SHA is rejected
- **WHEN** the requested SHA is not an ancestor of `origin/main`
- **THEN** `deploy.sh` refuses to build or deploy and reports why

#### Scenario: Prebuilt target-architecture artifact requires a trusted manifest
- **WHEN** an operator deploys with `PREBUILT_BIN` set (opt-in mode that skips the local build and test run)
- **THEN** `deploy.sh` SHALL require a manifest binding the full merged SHA to the full artifact SHA-256 and the Linux x86-64 architecture, refusing any mismatch (unknown manifest keys, duplicates, symlinks, wrong SHA, wrong digest, wrong architecture) before any transfer occurs; the skipped local build is disclosed in the deploy log

#### Scenario: Prebuilt artifact is validated as an immutable snapshot
- **WHEN** `deploy.sh` validates a `PREBUILT_BIN` artifact for transfer
- **THEN** it SHALL first copy the artifact and manifest into a private `mktemp -d` snapshot (umask 077), validate the snapshot's OWN bytes (SHA-256 against the manifest, `file -b` content check, and an ELF header type gate that parses the header bytes directly — accepting only ELF64 x86-64 `ET_EXEC`, or `ET_DYN` with a `PT_INTERP` program header (PIE executable), and rejecting `ET_REL` objects and interpreter-less shared objects), upload that same immutable snapshot copy, and never reopen the original path afterwards; the snapshot is removed by an EXIT trap after the outcome is known

#### Scenario: Concurrent deploys do not cross artifacts
- **WHEN** two deploys run overlapping in time
- **THEN** each uses a unique per-run staging directory, and the installer acquires one `flock` **in-process** (an fd held by the installer shell — no re-exec, no sentinel variable) in a fixed, administrator-owned lock directory keyed by the SHA-256 of the **canonicalized** live path, holding it through validation, preparation, swap, health check, and rollback — so artifacts and audit entries never cross SHAs even when the two deploys were configured with different staging roots or spelled `INSTALL_DIR` differently, while deploys to different targets never contend

#### Scenario: Lock redirection is rejected, not inherited
- **WHEN** `SNAP_DEPLOY_LOCK_DIR`, `SNAP_DEPLOY_LOCKED`, or `SNAP_DEPLOY_TEST_MODE` is present in the installer's environment
- **THEN** the installer refuses before touching anything (no marker beyond `rollback=none`, service untouched): the lock is fixed at `/run/lock/snap-deploy` and cannot be redirected or bypassed by inheritance; tests exercise the lock through a patched copy of the script, never through the environment

#### Scenario: Success requires a confirmed marker
- **WHEN** the installer exits zero but prints no valid `INSTALL_RESULT` marker
- **THEN** `deploy.sh` does not claim success: it audits `FAILED stage=install ... rollback=unknown`, exits non-zero, and retains the per-run staging directory

#### Scenario: Lock refusal is a confirmed no-op; ambiguous outcomes are not
- **WHEN** a deploy is refused because another deploy holds the lock
- **THEN** the installer emits its result marker with `rollback=none` (nothing was attempted), the deploy audits `stage=install ... rollback=none`, and staging is cleaned
- **WHEN** the install outcome is unclear — the installer crashed, was killed, or the connection dropped before printing a result marker
- **THEN** `deploy.log` records `rollback=unknown`, no success is ever claimed, and the per-run staging directory is **retained** on the runtime VM for manual inspection instead of being deleted

#### Scenario: Transfer failure is recorded
- **WHEN** a transfer or lock-acquisition step fails
- **THEN** `deploy.log` records the failure with the failing stage, SHA, and checksum

#### Scenario: IAP-tunneled runtime VM is a first-class target
- **WHEN** `SSH_TRANSPORT=gcp_iap` is set, `TRADER_HOST` is a GCE instance name, and `GCP_PROJECT`/`GCP_ZONE` are provided
- **THEN** all transfers and remote commands go through `gcloud compute ssh`/`scp` with `--tunnel-through-iap`, never plain OpenSSH

#### Scenario: IAP transport without project or zone refuses to run
- **WHEN** `SSH_TRANSPORT=gcp_iap` is set but `GCP_PROJECT` or `GCP_ZONE` is missing
- **THEN** the deploy exits with a usage error before building or transferring anything

#### Scenario: Install target must match the unit's ExecStart
- **WHEN** the runtime VM unit's `ExecStart` path differs from the configured install target
- **THEN** the installer fails with an explicit mismatch error **before** stopping the service or swapping any file

#### Scenario: Privileged install operations are narrowly scoped
- **WHEN** `REMOTE_SUDO` is configured for a runtime VM whose install directory and service management require root
- **THEN** only operations inside the install directory (prepared-file creation, copy, chmod, backup and swap renames) and systemctl state changes use the sudo prefix; staging writes and status queries run unprivileged

#### Scenario: Prepared binary fails before the service is stopped
- **WHEN** the new binary cannot be prepared inside `INSTALL_DIR` (e.g. a root-owned destination the deploy user cannot write)
- **THEN** `install.sh` fails before stopping the service or swapping anything, leaving the running service untouched, and no prepared temp file is left behind

#### Scenario: Staging is user-writable
- **WHEN** `deploy.sh` transfers artifacts to the runtime VM
- **THEN** a private per-run staging directory is created under the configured `REMOTE_STAGING_ROOT` (default `/tmp/snap-deploy-staging`) with `umask 077` and a unique `mktemp` name, never under the possibly root-owned `INSTALL_DIR`; the staging root is removed and per-run directories are cleaned up after install

#### Scenario: Unsafe staging base is refused
- **WHEN** `REMOTE_STAGING_ROOT` is a symlink or is not owned by the deploy user
- **THEN** `deploy.sh` refuses to transfer anything, records a transfer-stage failure, and leaves the runtime service untouched

#### Scenario: Staging permissions are enforced, not best-effort
- **WHEN** the staging root cannot be chmod'ed to `0700`, or its mode is not exactly `700` after the chmod
- **THEN** `deploy.sh` aborts with a transfer-stage failure before any artifact is transferred, leaving the runtime service untouched

#### Scenario: Invalid SSH_TRANSPORT is rejected up front
- **WHEN** `SSH_TRANSPORT` is neither `ssh` nor `gcp_iap`
- **THEN** `deploy.sh` exits with a usage error before running Cargo, building, or invoking any transport, in both dry-run and live modes

### Requirement: Checksum-Verified Atomic Swap with Rollback

The runtime VM SHALL verify the binary checksum before installation, install via an atomic swap that retains a `.prev` copy, and SHALL roll back to `.prev` automatically when the post-start health check fails.

#### Scenario: Health check failure triggers rollback
- **WHEN** the newly started binary fails its health check
- **THEN** the runtime VM restores `.prev`, restarts it, and reports the failed SHA without leaving the bad binary in place

#### Scenario: Checksum mismatch aborts install
- **WHEN** the transferred binary's checksum does not match
- **THEN** installation aborts before stopping the running service

#### Scenario: Failed first install is not left serving
- **WHEN** a first deploy (no `.prev` exists) fails its health check
- **THEN** installation stops the service, quarantines the failed binary only after confirmed `inactive`, and reports that no rollback target existed; a failed stop demands operator action

#### Scenario: Rollback failure is loud
- **WHEN** restoring `.prev` or restarting the service after rollback fails
- **THEN** installation exits non-zero with an explicit "operator action required" message instead of reporting success

#### Scenario: Rollback stops the failed process before restoring
- **WHEN** a swapped-in binary fails its health check and rollback restores the previous binary
- **THEN** the failed new process is stopped and confirmed `inactive` before the restore, and the service is restarted only if it was running before the deploy

#### Scenario: Swap preparation failures are audited
- **WHEN** staging the new binary (`cp`/`chmod`) or backing up the live binary via hard link fails
- **THEN** the failure is routed through rollback and recorded in `deploy.log` with its rollback status, rather than aborting silently

#### Scenario: Interruption never removes the live binary
- **WHEN** installation is interrupted anywhere at or after the backup step — including just before the final rename
- **THEN** the backup is made by hard link (renamed into `.prev` while `$LIVE` stays in place) and the live binary is replaced with a single atomic `mv -T`, so `$LIVE` always exists and is executable, and the rollback target is a hard link to the previous inode that survives independently of `$LIVE`
- **WHEN** a previous interrupted run left `.prev` sharing the live inode (killed between backup and rename)
- **THEN** the next run clears the stale backup before moving the new one into place — GNU `mv` refuses same-file moves — and the deploy still completes with `.prev` holding the previous build

### Requirement: Drain Signal Compatibility

The runtime service SHALL be configured so that stopping it triggers the application's graceful drain. While the application handles only SIGINT, the service unit SHALL use `KillSignal=SIGINT` so `systemctl stop` drains instead of killing without flush.

#### Scenario: Service stop drains before swap
- **WHEN** the service is stopped during a deploy
- **THEN** the application receives SIGINT, flushes pending records within the drain timeout, and checkpoints before exit

#### Scenario: Unit signal mismatch aborts deploy
- **WHEN** the service unit's effective `KillSignal` (numeric or name form: `2`, `SIGINT`, `INT`) is not SIGINT, or cannot be queried
- **THEN** `install.sh` refuses to stop the service and aborts before any swap

#### Scenario: Drain wait is bounded and enforced
- **WHEN** the service is stopped for a swap
- **THEN** installation issues a non-blocking stop and polls `ActiveState` up to the drain timeout, permitting the swap only at exact `inactive`; `deactivating` is treated as pending and a query error or timeout aborts without swapping

#### Scenario: The swap gate is always an ActiveState query
- **WHEN** the unit is already `deactivating` out-of-band (an `is-active` check would report false)
- **THEN** installation still queries `ActiveState`, stops the unit, and waits for exact `inactive` before swapping

#### Scenario: Rollback restarts only what the deploy stopped
- **WHEN** the unit arrives in a non-inactive state that is not `active` (e.g. an operator's stop already in progress, or `failed`)
- **THEN** installation waits for `inactive` before swapping but never restarts the unit on rollback; only a unit that was `active` when the deploy began is considered ours to restart

### Requirement: Deploy Audit Log

Each deployment SHALL append SHA, timestamp, operator, checksums, health-check result, and rollback status to `deploy.log` on the compiler VM.

#### Scenario: Audit trail for a deploy
- **WHEN** a deploy completes or fails
- **THEN** `deploy.log` contains one entry recording the full outcome, including the rollback status parsed from the installer's single `INSTALL_RESULT rollback=<restored|failed|first_install_stopped|none>` marker (`rollback=unknown` when no trustworthy result is available), sufficient to reconstruct what shipped when

### Requirement: Staging EnvironmentFile Carries the GCP Sink Contract

The staging provisioner SHALL NOT write legacy `CLOUD_LOG_API_URL`,
`CLOUD_LOG_API_KEY`, or legacy watch-file settings, which the
`SINK_PROVIDER=gcp` path ignores. A newly created EnvironmentFile SHALL
carry the full GCP sink contract — `SINK_PROVIDER=gcp`, `SOURCE_PATHS`,
`GCL_PROJECT_ID`, `GCL_LOG_NAME`, `CHECKPOINT_PATH`, and
`STARTUP_POLICY=backfill` — authenticated by the VM instance identity via the
metadata server, so the file holds no secret.

#### Scenario: Explicit project id is required before any mutation

- **WHEN** provisioning runs without an explicit, valid `GCL_PROJECT_ID`
- **THEN** it fails before creating or modifying anything (no directories,
  lock dir, EnvironmentFile, or unit is touched)

#### Scenario: New EnvironmentFile is published without clobbering

- **WHEN** the EnvironmentFile does not exist
- **THEN** the provisioner creates a unique temp file in the destination
  directory with **privileged `mktemp` (mode `0600` from creation)**, fills it
  through privileged I/O, validates the six contract settings from a single
  privileged snapshot, and publishes it with a same-directory `ln -T --`
  hard link (Debian/Linux target; **no plain-`ln` fallback**, which could
  follow a symlink or write inside a directory) that refuses to replace an
  existing destination — never check-then-move
- **AND** when publication loses a race, the loser confirms the winner with
  lstat-class checks and re-reads it with privileged I/O, **adopting** it
  only when it is a regular, non-symlink file whose parsed settings validate;
  a symlink or directory destination is refused and never followed or written
  into; nothing is ever clobbered
- **AND** the JSONL source file need not exist for a valid configured service
  (a missing source is tolerated until it appears)
- **AND** provisioning never starts or enables the service

#### Scenario: Existing EnvironmentFile is validated from one privileged snapshot

- **WHEN** the EnvironmentFile destination exists (or is a symlink or
  directory — both refused before any mutation)
- **THEN** the provisioner reads it ONCE with a privileged `cat` snapshot and
  parses it as a **strict canonical EnvironmentFile subset** (never sourcing
  the file): blank lines, column-0 comments, and canonical `KEY=VALUE`
  assignments only — **indented or whitespace-variant assignments (e.g.
  `KEY = value`, quoted or trailing-space forms) are rejected as malformed
  data errors reported by line number without printing line content** — plus
  required keys, uniqueness (duplicate keys rejected), allowed keys only,
  legacy sink keys rejected, `SINK_PROVIDER` must be `gcp`, and the project
  must equal the requested one
- **AND** an unreadable file fails the run before any directory or service
  mutation, with the file's mode and content preserved
- **AND** on mismatch it lists only the key names needing repair, without
  printing values, and leaves the file and all services untouched
- **AND** only `SINK_PROVIDER` and `GCL_PROJECT_ID` values are pinned;
  `SOURCE_PATHS`, `GCL_LOG_NAME`, `CHECKPOINT_PATH`, and `STARTUP_POLICY`
  are operator-editable — provisioning requires only that they be present
  and canonical, and leaves conforming operator values untouched
- **AND** a conforming existing file is left untouched (idempotent re-run)
