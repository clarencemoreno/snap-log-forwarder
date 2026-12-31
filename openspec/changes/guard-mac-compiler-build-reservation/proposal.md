# Change: Guard Mac Compiler Builds With Shared VM Reservation

## Why

Issue #97 identifies a shared-VM lifecycle gap in the Mac MVP path. The common
staging wrapper restores the Titan-Infra reservation, but the Mac-specific
build phase currently writes and builds on `titan-compiler-vm` before entering
the guarded wrapper. That can consume or invalidate a Titan-Trader-owned VM
session and can lose the build if ownership changes during compilation.

The fix must make reservation ownership the prerequisite for every shared-VM
operation, including Mac artifact preparation.

## What Changes

- Acquire and verify one Infra-managed lease before any shared-VM lifecycle,
  remote checkout, build, test, artifact copy, deploy, or drill mutation.
- Reject Titan-Trader ownership or an unowned/running VM without remote build,
  scheduling, start, stop, or release action.
- Move Mac compiler build/test/artifact retrieval inside the guarded owned
  lifecycle, preferably through a platform-specific artifact hook in the common
  wrapper.
- Keep Mac and Cloud Shell staging/production dispatch behind the existing
  `mvp-deploy` interface.
- Keep standalone preflight/dry-run read-only. If no verified local or prebuilt
  artifact is available, fail clearly without cloning, deleting, or compiling
  on the shared VM.
- Preserve exact app/run/generation/VM identity checks and per-run remote paths.

## Scope

This change does not implement production migration or live production deploy.
It does not weaken the staging-only production boundary, install/rollback
semantics, or exact-SHA/provenance gates.

Issue: #97

## Acceptance

- Mac live staging from `TERMINATED` follows:
  acquire -> verify -> arm/verify stop protection -> start -> build/test ->
  validate artifact -> deploy -> stop/verify -> clear/release.
- Titan-Trader ownership or a competing/running VM refuses without remote
  writes, SSH build, scheduling, start, stop, or lease release.
- Lost ownership or build failure stops later writes/deploy and preserves
  reservation/cleanup state.
- Standalone preflight/dry-run performs no remote clone, delete, build, start,
  stop, scheduling, or lease action.
