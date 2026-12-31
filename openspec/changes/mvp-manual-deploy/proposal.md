# Change: Two-Iteration MVP Deployment

## Why

The repository needs a small, reliable MVP deployment path before adopting the
larger Cloud Shell orchestration. The first implementation should run from the
operator's local Mac, prove staging and production contracts independently, and
preserve the lessons learned for a later Cloud Shell implementation.

This change is divided into two iterations:

1. **Iteration 1: local Mac MVP.** Implement and prove a staged, operator-run
   deployment for both staging and production.
2. **Iteration 2: Cloud Shell MVP.** Adapt the proven workflow to Google Cloud
   Shell using separate scripts and Make targets, then consolidate both paths
   behind a consistent interface.

For production, complete and validate the Mac mini targets first, then port
their proven acceptance contract to Cloud Shell. The common dispatcher remains
`make mvp-deploy PLATFORM=mac|cloud-shell ENVIRONMENT=production SHA=<full-merged-sha>`.
Read-only is the default. Migration and live deployment require separate
recorded owner approvals. Implementation does not authorize either operation.

Issue context: #72.

## Iteration 1: Local Mac MVP

The local-Mac path will:

- Run from macOS and use IAP tunneling to the runtime VMs.
- Use plain SSH and SCP through a local IAP tunnel only. Never use
  `gcloud compute ssh` or `gcloud compute scp`, because those commands can
  publish keys or mutate project metadata.
- Build Linux x86-64 artifacts only on `titan-compiler-vm`; never attempt to
  deploy a macOS ARM64 binary or use Lima as the MVP artifact builder.
- Start with staging, including preflight, SHA selection, dry-run, live
  deployment, canary delivery, checkpoint advancement, rollback drill, and
  cleanup.
- Deploy to production only after staging passes and explicit operator approval
  is recorded separately from the deployment approval.
- Require two production decisions: migration approval first, live-deploy
  approval second. Neither approval implies the other.
- Use small Make targets for each operational stage so failures can be isolated.
- Consolidate the small targets behind one local-Mac MVP entry point.

The local-Mac MVP must not weaken deployment refusal gates: exact merged SHA,
target environment, Linux x86-64 artifact, IAP route, service contract,
checkpoint, and environment-specific approval remain mandatory.

## Iteration 2: Cloud Shell MVP

The Cloud Shell path will be implemented after the local-Mac MVP succeeds. It
will:

- Use separate Cloud Shell setup, orchestration, and evidence files.
- Reuse the proven local-Mac acceptance rules rather than copying legacy scripts
  wholesale.
- Provide small Make targets for the same operational stages.
- Consolidate the small targets behind one Cloud Shell MVP entry point.
- Eventually use the same public Make command shape as the local-Mac path,
  selected by an explicit platform or host mode.

## Consolidation Goal

The implementation phases should end in mini Make commands that compose into
one MVP deployment command for each host, and then into one common Make command
interface:

```text
make mvp-deploy PLATFORM=mac ENVIRONMENT=staging SHA=<full-merged-sha>
make mvp-deploy PLATFORM=cloud-shell ENVIRONMENT=staging SHA=<full-merged-sha>
```

The exact command names may be refined during implementation, but they must
remain explicit, documented, testable, and free of floating branch or "latest"
resolution.

## Fixed Environment Targets

| Setting | Staging | Production |
| --- | --- | --- |
| Project | `portfolio-manager-485109` | `portfolio-manager-485109` |
| Zone | `us-central1-a` | `us-central1-a` |
| VM | `titan-compiler-vm` | `portfolio-manager-rust` |
| Service | `snap-log-forwarder-staging` | `snap-log-forwarder` |
| EnvironmentFile | `/etc/default/snap-log-forwarder-staging` | `/etc/snap/env` |
| Install directory | `/opt/snap-staging` | `/opt/snap` |
| Binary | `snap-log-forwarder` | `snap-log-forwarder` |
| Cloud Logging log | `snap-log-forwarder-staging` | `titan-trader-diagnostics` |
| Canary timeout | 5 minutes | 5 minutes |

## Verified Production Baseline

Read-only IAP verification confirmed that production is not yet on the
Cloud Shell runtime contract:

- VM `portfolio-manager-rust` is active and running.
- Service `snap-log-forwarder` is active and enabled.
- `ExecStart` is `/usr/local/bin/snap-log-forwarder`.
- `EnvironmentFile` is `/etc/default/snap-log-forwarder`.
- `/opt/snap` and `/etc/snap` are absent.
- `/opt/snap/snap-log-forwarder` is absent.
- `/etc/tmpfiles.d/snap-deploy.conf` is absent.
- The running process is `/usr/local/bin/snap-log-forwarder`.
- The running executable digest is
  `e5b0fce3c64aba66b4524bc4dbce1b4d3009e1333f5014ea0d1313d31c0a3604`.
- The checkpoint is `/var/lib/snap-log-forwarder/checkpoints.json`.

This is the migration baseline, not an assumed state. The migration plan may
record this configuration for evidence, but it is not required to create a
restoration backup before changing it.

The machine-readable local-Mac target map is
`openspec/changes/mvp-manual-deploy/local-mac-target-map.env`. It contains only
target identities and paths, not credentials or EnvironmentFile values. Future
Mac Make targets must consume this map or preserve these values exactly.

The machine-readable Cloud Shell target map is
`openspec/changes/mvp-manual-deploy/cloud-shell-target-map.env`. It is separate
from the Mac map because host setup, evidence handling, and invocation differ.
It contains the same environment contract values and no credentials or secret
configuration.

## Shared Acceptance Rules

- Deploy only a complete SHA already merged into `origin/main`.
- Every live path must resolve exactly one full 40-hex commit SHA; abbreviated,
  branch, tag, workspace, and floating `origin/main` resolution is refused.
- The exact SHA must pass provenance verification before preflight, artifact
  creation, dry-run, or live deployment.
- Build the artifact only on `titan-compiler-vm`, test it there, and verify it
  as a Linux x86-64 ELF artifact bound to the exact SHA.
- Validate the SHA-256 checksum and a trusted manifest before transfer or
  deployment. Revalidate an immutable local snapshot after transfer.
- Use IAP tunneling for every VM operation.
- Run read-only preflight before mutation.
- Run dry-run before live deployment.
- Generate a unique canary ID and require that exact ID in the selected
  Cloud Logging project/log/source.
- Poll for the exact ID within five minutes, not for a newer or unrelated record.
- Capture populated checkpoint metadata before deployment and after canary
  delivery, and require it to advance. A log or timestamp alone is insufficient.
- Require proof of the running process digest.
- Confirm staging cleanup and VM termination; keep production VM running.
- Preserve evidence and failure output on both success and failure.
- Classify every outcome as success, confirmed failure/rollback, or ambiguous,
  and never report ambiguous cleanup as success.
- Never print or commit credential material.

## Explicitly Out of Scope

- CI-triggered deployment.
- Unattended production deployment.
- Parallel deployment orchestration.
- VM creation.
- Secret creation or secret value storage.
- Automatic code changes or speculative architecture work.

## Impact

This proposal documents a two-iteration implementation plan. It does not implement
deployment code, Makefile entries, scripts, or application behavior in this
change.
