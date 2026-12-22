# Design: Production Migration (legacy → Cloud Shell contract)

This design resolves the open questions left by the first review of this
change. It is normative for `tasks.md` Phase 3.

## 1. Backup location and verification

- Backups go to `/root/snap-migration-backups/<UTC-timestamp>/`, created
  root-owned mode `0700` via `sudo -n install -d`.
- Contents: `snap-log-forwarder.service.bak`, `snap-log-forwarder.env.bak`
  (the legacy EnvironmentFile), and `SHA256SUMS` covering both.
- Verification: re-read each backup with a privileged `sudo -n cat`
  snapshot and compare its digest against `SHA256SUMS` before any other
  mutation. A missing, unreadable, or digest-mismatched backup aborts the
  migration. The operator confirms the backup directory path and digests
  (filenames only) before proceeding.

## 2. Unit template

The migration does **not** write a fresh unit from a template. It edits
the existing unit in place, changing only:

- `ExecStart` → `/opt/snap/snap-log-forwarder`
- `EnvironmentFile` → `/etc/snap/env`
- `KillSignal` → `SIGINT`
- `TimeoutStopSec` → `45s` (if absent or zero/infinite)

`User`, `Group`, `Restart`, `RestartSec`, `After`, `[Install]`, and any
other directives are preserved verbatim. The edit is made on a privileged
temp copy, validated (the four fields above, plus `systemd-analyze
verify` if available), then atomically moved into place, followed by
`systemctl daemon-reload`.

## 3. EnvironmentFile migration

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

## 4. Directory creation

`/opt/snap`, `/run/lock/snap-deploy`, and `/etc/snap` are created with
`sudo -n install -d -o root -g root -m 0755` (matching `provision.sh:165`
and the `install.sh:93-98` lock-dir requirements). Existing directories
are left untouched; a non-root-owned or group/other-writable lock dir
aborts the migration.

## 5. Restore procedure

If any step after the first mutation fails, or if `--preflight-only`
fails after migration, restore in this order:

1. Restore the unit from the backup (`sudo -n cp` + `daemon-reload`).
2. Restore the legacy EnvironmentFile from the backup.
3. Verify `systemctl show` matches the backup digests and that the
   running process is still the pre-migration binary (the migration never
   stopped it, so restore is config-only).
4. Record the restore in evidence; do not attempt a deploy.

The restore path is covered by harness tests (task 3.2) before any
production run.

## 6. Expected post-migration state

After `daemon-reload`, `systemctl show` reflects the new unit, but the
running process still executes `/usr/local/bin/snap-log-forwarder` until
the first live deploy. `--preflight-only` and `DRY_RUN_ONLY=1` must pass
in this state; they do not require the new binary to be running.

## 7. Refusals

The migration exits non-zero without modifying any file when: the target
already matches the contract; `sudo -n` fails; a backup is missing or
unreadable; the legacy file contains legacy/non-canonical keys; or the
checkpoint file recorded in the legacy file does not exist.
