# Design: Guarded Mac Compiler Build

## Context

The shared compiler VM is owned cooperatively by Titan-Infra reservations.
Snap currently has one guarded staging wrapper and an older Mac-specific build
path that runs before wrapper lease ownership. The two paths must be unified
without duplicating reservation acquisition or lifecycle cleanup.

## Required Ordering

For live Mac staging and drill operations:

1. Resolve exact SHA and target contract.
2. Acquire the Snap reservation.
3. Verify exact app, run ID, generation, and target VM identity.
4. Confirm VM is `TERMINATED` or already owned in an explicitly supported state.
5. Arm and verify independent VM stop protection.
6. Start the VM and verify the exact start operation when attribution is uncertain.
7. Wait for IAP/SSH readiness.
8. Create a per-run remote checkout/build directory.
9. Build, test, emit manifest, copy artifact locally, and validate it.
10. Run preflight/dry-run/live deploy using the same artifact and pinned SHA.
11. Stop and verify `TERMINATED`.
12. Clear/read back scheduling, then release the exact reservation.

Any failure before a later step must prevent later writes/deploy. Any failed
ownership or cleanup check retains the reservation and reports reconciliation.

## Read-Only Modes

`--preflight-only` and `--dry-run-only` must not start, stop, clone, delete,
compile, or schedule the shared VM. They may use an already-verified local or
prebuilt artifact. Missing artifact/tool prerequisites fail before mutation.

Remote build/artifact preparation is an explicit live phase.

## Delegation and Scripts

The common guarded wrapper should own reservation and lifecycle orchestration.
Mac and Cloud Shell should supply only platform-specific artifact preparation
hooks. Neither hook should acquire or release a lease independently.

The implementation should reuse the existing reservation CLI, IAP transport,
manifest/ELF validation, evidence, and result-marker helpers rather than
introducing a parallel installer or deployment path.

## Ambiguous Outcome Rules

- Lost reservation ownership blocks all later remote writes/deploy.
- Lost start/stop response requires attributable operation evidence.
- Unknown cleanup retains the lease and cap.
- A single `TERMINATED` snapshot is not enough to prove uncertain start
  attribution.
