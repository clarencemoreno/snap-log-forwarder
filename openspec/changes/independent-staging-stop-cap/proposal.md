# Change: Independent Staging VM STOP Cap

## Why

Issue #98 identifies a lifecycle gap: the Snap staging wrapper acquires a shared
VM reservation and clears existing scheduling, but it does not arm a GCE
instance-termination cap before start. The guest systemd timer is only installed
after IAP/SSH is ready, so controller loss or inaccessible guest state can leave
the VM running indefinitely.

The GCE `maxRunDuration` plus `instanceTerminationAction=STOP` cap is an
independent host-side safety boundary and must be verified before VM start.

## What Changes

- Reuse the reviewed Titan-Infra watchdog/lifecycle mechanism or extract the
  already-reviewed drill mechanism into a common staging lifecycle helper.
- Require exact Snap reservation ownership and the same `TERMINATED` VM identity
  before scheduling mutation.
- Before start, set and read back:
  - exact bounded duration;
  - `instanceTerminationAction=STOP`;
  - exact target VM/scheduling fields.
- Refuse start on failed set/readback or owner/VM mismatch.
- Preserve exact start-operation attribution for lost-response and delayed-start
  cases.
- On normal cleanup, verify attributable `TERMINATED`, clear scheduling, read
  back cleared fields, then release the exact reservation.
- Retain lease and cap on ambiguous cleanup or failed clear/readback.

## Scope

This change does not change production VM lifecycle. It applies to common
Snap staging start/stop flows, including Mac and Cloud Shell dispatch.

Issue: #98

## Acceptance

- Acquire -> verify owner -> set/read back STOP cap -> start ordering is enforced.
- Controller death immediately after start leaves GCE STOP enforcement active.
- Lost start response, delayed start, and ambiguous stop retain the cap/lease.
- Normal completion verifies termination, clears/readbacks scheduling, and
  releases only then.
- Dry-run/preflight remain nonmutating and never arm scheduling.
