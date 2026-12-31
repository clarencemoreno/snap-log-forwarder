# Design: Production Migration (legacy → Cloud Shell contract)

This design resolves the open questions left by the first review of this
change. It is normative for `tasks.md` Phase 3.

## 1. Baseline capture and verification

- Record a read-only baseline before mutation: unit paths/directives,
  EnvironmentFile key names, running executable digest, on-disk binary
  digest, checkpoint path/meta, and service/VM state.
- No restoration backup is created. Migration is deliberately forward-only.
- The baseline is evidence only; it is not used to restore legacy files after
  a failed migration or deploy.

## 2. Seed the new executable before publishing the unit

Never publish a unit pointing to a missing executable. Before
`daemon-reload`:

1. Verify the legacy running executable: digest of `/proc/<MainPID>/exe`
   must equal the digest of the on-disk legacy binary.
2. Serialize with the install lock (`/run/lock/snap-deploy`, see §4) so a
   concurrent installer cannot swap the binary mid-migration.
3. Seed `/opt/snap/snap-log-forwarder` with a root-owned executable copy
   of those exact bytes via same-directory temp + digest verification +
   atomic rename. Refuse if the target already exists with different
   bytes; if it exists with identical bytes, leave it.
4. Validate the migrated environment with the old binary and the
   effective unit (e.g. `systemd-analyze verify` if available, plus a
   dry parse of the new EnvironmentFile as data).

Seeding establishes a runnable prior binary at the new install path before
the unit is repointed. It also ensures the subsequent deploy can perform its
normal atomic-swap transaction.

## 3. Unit template

The migration does **not** write a fresh unit from a template. It edits
the existing unit in place, changing only:

- `ExecStart` → `/opt/snap/snap-log-forwarder` (preserving any existing
  arguments; if the legacy `ExecStart` has arguments or drop-ins that
  cannot be carried over, refuse and report the unsupported layout)
- `EnvironmentFile` → `/etc/snap/env`
- `KillSignal` → `SIGINT`
- `TimeoutStopSec` → `45s` (if absent or zero/infinite)

`User`, `Group`, `Restart`, `RestartSec`, `After`, `[Install]`, and any
other directives are preserved verbatim. The edit is made on a privileged
temp copy, validated (the four fields above, plus `systemd-analyze
verify` if available), then atomically moved into place, followed by
`systemctl daemon-reload`.

## 4. EnvironmentFile migration

- Parse the legacy file as data (never sourced), using the same canonical
  six-key rules as `provision.sh` (`SINK_PROVIDER`, `SOURCE_PATHS`,
  `GCL_PROJECT_ID`, `GCL_LOG_NAME`, `CHECKPOINT_PATH`, `STARTUP_POLICY`).
- Carry over `SOURCE_PATHS`, `CHECKPOINT_PATH`, `STARTUP_POLICY`, and
  `GCL_PROJECT_ID` verbatim; set `SINK_PROVIDER=gcp` and
  `GCL_LOG_NAME=titan-trader-diagnostics`.
- If the legacy file contains legacy keys (`CLOUD_LOG_API_URL`,
  `CLOUD_LOG_API_KEY`, `WATCH_FILE_PATH`, `RUST_LOG_JSON_PATH`) or any
  non-canonical key, the migration **refuses** and reports key names only.
  An operator must first remove or explicitly map those keys; the
  migration never silently drops configuration.
- Write `/etc/snap/env` via privileged `mktemp` (mode `0600` from
  creation), validate the snapshot, then atomically move it into place.

## 5. Directory creation and boot-time lock recreation

`/opt/snap` and `/etc/snap` are created with
`sudo -n install -d -o root -g root -m 0755` (matching `provision.sh:165`).
Existing directories are left untouched.

`/run` is volatile, so `/run/lock/snap-deploy` must be recreated on every
boot. Provision `/etc/tmpfiles.d/snap-deploy.conf` containing
`d /run/lock/snap-deploy 0755 root root -`, apply it with
`systemd-tmpfiles --create` for the current boot, and refuse symlinks or
unsafe ownership/modes. This applies to both environments (staging via
`provision.sh`, production via the migration). Temporary state is deleted
only in tests, never on the VMs.

## 6. Failure handling

If a mutation fails or `--preflight-only` fails after migration, record the
stage and actual state. Do not silently restore the legacy unit or
EnvironmentFile. The migration is forward-only; only a separately authorized
operator action may repair or redeploy the contract.

## 7. Expected post-migration state

After `daemon-reload`, `systemctl show` reflects the new unit, but the
running process still executes `/usr/local/bin/snap-log-forwarder` until
the first live deploy. `--preflight-only` and `DRY_RUN_ONLY=1` must pass
in this state; they do not require the new binary to be running.

## 8. Refusals

The migration exits non-zero without modifying any file when: the target
already matches the contract; `sudo -n` fails; the read-only baseline cannot
be verified; the legacy file contains unmapped/unsupported keys; the
legacy `ExecStart` has arguments or drop-ins that cannot be carried over;
the running executable digest does not match the on-disk legacy binary;
or the checkpoint file recorded in the legacy file does not exist.
