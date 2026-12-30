# Change: MVP Manual Staging Deployment

## Why

The current deployment orchestration is larger than an operator needs for the
first staging MVP. The remaining known acceptance blocker is canary/checkpoint
handling: a canary is not sufficient unless the exact record is observed and
the configured checkpoint advances.

This change defines a small manual staging deployment with no automated
rollback or evidence machinery.

Issue context: #72.

## What Changes

- Add a local `make mvp` entry point intended to run from macOS.
- Launch `titan-compiler-vm` in
  `portfolio-manager-485109/us-central1-a`.
- Arm a fixed 30-minute VM poweroff timer before deployment work.
- Pin and record one complete release SHA; do not use a floating branch or
  "latest" commit.
- Build and test on the VM in `/tmp/snap-log-forwarder-mvp`.
- Install and start the staging service with the repository's staging contract:
  `snap-log-forwarder-staging`, `/opt/snap-staging`, and
  `/etc/default/snap-log-forwarder-staging`.
- Run smoke checks, then require exact-ID canary observation and checkpoint
  advancement within five minutes.
- Stop the service, stop the VM, and verify both stopped.
- On every failure or abort, stop the service and VM and report the failing
  stage. There is no old-binary restore.

## Fixed Defaults

| Setting | Fixed value |
| --- | --- |
| Entry point | `make mvp` |
| Project | `portfolio-manager-485109` |
| Zone | `us-central1-a` |
| VM | `titan-compiler-vm` |
| Hard cap | 30 minutes |
| Build folder | `/tmp/snap-log-forwarder-mvp` |
| Staging service | `snap-log-forwarder-staging` |
| Staging EnvironmentFile | `/etc/default/snap-log-forwarder-staging` |
| Staging install directory | `/opt/snap-staging` |
| Canary timeout | 5 minutes |

The staging service, EnvironmentFile, and install directory are the repository's
current staging values and take precedence over draft production-style values.

## Explicitly Out of Scope

- VM reservation or lease ownership
- Evidence-bucket upload
- Prebuilt artifact manifests
- Automatic old-binary restore or rollback
- Parallel deployment orchestration
- CI-triggered deployment

## Impact

This proposal requires a future implementation of `make mvp`; it does not
implement deployment code, scripts, Makefile entries, or application behavior
in this change.
