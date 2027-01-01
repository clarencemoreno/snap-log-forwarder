# Design: Independent GCE STOP Cap

## Context

The reservation deadline is advisory. The guest auto-stop timer is not an
independent VM-boundary guarantee. Snap staging lifecycle needs GCE scheduling
verified before start and retained until attributable cleanup.

## Required Lifecycle

1. Acquire exact shared reservation.
2. Verify exact app/run/generation and VM identity.
3. Confirm VM is `TERMINATED`.
4. Confirm no conflicting scheduling or only stale owned scheduling that the
   approved lifecycle can safely clear.
5. Set approved bounded duration and `instanceTerminationAction=STOP`.
6. Read back and verify exact scheduling fields.
7. Start VM and retain exact start operation identity.
8. Wait for IAP/SSH and deploy only after verified ownership/cap.
9. On cleanup, reconcile exact start attribution.
10. Verify same VM `TERMINATED`.
11. Clear scheduling and read back exact cleared fields.
12. Release exact reservation only after both VM and scheduling are confirmed.

## Failure Rules

- Set or readback failure means no start.
- Ownership mismatch means no start/stop/reschedule.
- Lost start response remains ambiguous until the exact start operation is
  found and terminal or ownership can be reconciled.
- Ambiguous stop or scheduling clear retains the cap and reservation.
- Dry-run/preflight never start, schedule, stop, or release.

## Shared Helper

The implementation should reuse reviewed drill/watchdog logic if it already
provides exact operation attribution and scheduling verification. It must not
maintain an independent, weaker timer implementation.

The normal wrapper, Mac dispatcher, Cloud Shell dispatcher, drill, and manual
lease release should share lifecycle invariants while retaining their existing
user-facing entry points.
