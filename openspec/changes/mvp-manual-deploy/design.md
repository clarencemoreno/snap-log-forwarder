# Design: MVP Manual Staging Deployment

## Context

The MVP is a human-operated staging deployment run from the operator's Mac.
It deliberately omits the existing reservation, evidence, manifest, and
rollback subsystems.

The remaining blocker is acceptance: exact canary delivery and an actual
checkpoint change must both succeed. A live log record alone is insufficient.

## Fixed Execution Flow

1. Start from a Mac and invoke `make mvp`.
2. Launch `titan-compiler-vm` in project
   `portfolio-manager-485109`, zone `us-central1-a`.
3. Arm `systemd-run --on-active=30min` equivalent poweroff behavior before
   clone/build/deploy work.
4. Clone and pin one exact full SHA in
   `/tmp/snap-log-forwarder-mvp`; no branch or "latest" resolves at build time.
5. Compile on the Linux VM and run the quick test command
   `cargo test --locked -- --test-threads=1`, followed by the Linux release
   build.
6. Install and start `snap-log-forwarder-staging` under
   `/opt/snap-staging` using
   `/etc/default/snap-log-forwarder-staging`.
7. Run smoke checks and verify the running process where applicable.
8. Capture pre-canary checkpoint metadata. Append one unique canary record.
   Observe that exact ID in Cloud Logging within five minutes, then require
   populated, changed post-canary checkpoint metadata.
9. Stop `snap-log-forwarder-staging`, verify it stopped, stop
   `titan-compiler-vm`, and verify it is `TERMINATED`.

## Failure and Abort Semantics

Every failure or operator abort enters the same cleanup path:

- stop `snap-log-forwarder-staging`;
- verify it stopped;
- stop `titan-compiler-vm`;
- verify the VM is `TERMINATED`;
- report the failing stage.

There is no old-binary restore. Cleanup must not be replaced with deployment
rollback, evidence upload, or lease release.

## Checkpoint Acceptance

Pre-canary and post-canary metadata must identify the checkpoint file's state.
The canary is successful only when both gates pass:

- Cloud Logging contains the exact unique canary ID; and
- post-canary metadata is non-empty and different from pre-canary metadata.

Missing, `unavailable`, empty, or unchanged checkpoint metadata is failure.

## Alternatives and Tradeoffs

This MVP drops reservation, evidence retention, manifests, and rollback in
exchange for fewer moving parts and a predictable operator stop. It retains
the risks of manual SHA selection, manual installation, interrupted commands,
and a check that depends on the deployed service reading the configured source
and checkpoint file.
