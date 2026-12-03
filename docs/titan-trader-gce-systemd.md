# Titan-Trader GCE systemd deployment

This runbook describes the Snap forwarder on the `portfolio-manager-rust` VM in
project `portfolio-manager-485109`. It forwards the Titan-Trader append-only
JSONL diagnostics to the `titan-trader-diagnostics` Cloud Logging log. The
forwarder uses the VM service account through the GCE metadata server; it does
not need a key file or environment token.

## Required VM access

Only the Trader VM's attached service account needs `roles/logging.logWriter`
in the destination project and a VM access scope that allows the Logging API.
The compiler VM only builds binaries and does not need Logging write access.

## Service configuration

Install the Linux binary as `/usr/local/bin/snap-log-forwarder` and configure
`/etc/default/snap-log-forwarder`:

```ini
SINK_PROVIDER=gcp
SOURCE_PATHS=/var/lib/titan-trader/diagnostics/events.jsonl,/var/lib/titan-trader/diagnostics/application.jsonl
STARTUP_POLICY=tail
CHECKPOINT_PATH=/var/lib/snap-log-forwarder/checkpoints.json
GCL_PROJECT_ID=portfolio-manager-485109
GCL_LOG_NAME=titan-trader-diagnostics
GCL_RESOURCE_TYPE=global
POLL_INTERVAL_MS=250
GCL_BATCH_FLUSH_MS=1000
RUST_LOG=info
```

The systemd service runs as the VM's `clydemoreno_gmail_com` OS Login account,
stores checkpoints under `/var/lib/snap-log-forwarder`, restarts after
unexpected failure, and uses `SIGINT` for graceful drain on stop. Its systemd
unit is `/etc/systemd/system/snap-log-forwarder.service`:

```ini
[Unit]
Description=Forward Titan-Trader JSONL diagnostics to Google Cloud Logging
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=clydemoreno_gmail_com
Group=clydemoreno_gmail_com
EnvironmentFile=/etc/default/snap-log-forwarder
ExecStart=/usr/local/bin/snap-log-forwarder
Restart=on-failure
RestartSec=5s
KillSignal=SIGINT
TimeoutStopSec=45s
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
StateDirectory=snap-log-forwarder
StateDirectoryMode=0700
UMask=0077

[Install]
WantedBy=multi-user.target
```

Enable and inspect it with:

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now snap-log-forwarder.service
systemctl is-active snap-log-forwarder.service
sudo journalctl -u snap-log-forwarder.service -f
```

The Trader runtime creates `application.jsonl` and `events.jsonl` after it
starts. Snap can start first and wait while those files are absent. With
`STARTUP_POLICY=tail`, a fresh forwarder skips pre-existing file contents and
forwards newly appended complete JSONL records. Its checkpoint preserves
acknowledged byte offsets across service restarts.

## Verify Cloud Logging delivery

Use a separate smoke log name and temporary JSONL files before enabling or
changing the production service. Unset all credential overrides so the test
exercises GCE metadata authentication. Verify both synthetic marker entries by
reading the smoke log from Cloud Logging. Never place real credentials in the
environment file. The smoke log is separate from `titan-trader-diagnostics`
and should be excluded from Titan-Core training data.

For production records, filter `titan-trader-diagnostics` by the exact Trader
`run_id` and confirm the expected `events.jsonl` and `application.jsonl`
records arrive. Local JSONL remains the source of truth; forwarding is
at-least-once, so a crash after Cloud Logging accepts a batch but before the
checkpoint is saved can produce duplicates.

## Operations

```bash
systemctl status snap-log-forwarder.service
sudo journalctl -u snap-log-forwarder.service --since today --no-pager
sudo systemctl restart snap-log-forwarder.service
sudo systemctl stop snap-log-forwarder.service
```

Stopping the service sends `SIGINT` and waits up to 45 seconds for a graceful
drain. Do not remove the checkpoint file during routine restarts. If a complete
replay is intentionally needed, stop the service and use a separate checkpoint
only after reviewing the duplicate-delivery impact.
