# Tasks: Independent Staging VM STOP Cap

All tasks are implementation tasks. No live VM action is authorized by this
change.

## 1. Shared Lifecycle Helper

- [ ] 1.1 Extract or reuse verified drill/watchdog scheduling and start-operation logic.
- [ ] 1.2 Require exact app/run/generation and target VM identity.
- [ ] 1.3 Refuse unexpected pre-existing scheduling before mutation.
- [ ] 1.4 Verify exact bounded duration and STOP termination action after set.

## 2. Wrapper Integration

- [ ] 2.1 Add cap set/readback before every normal staging start.
- [ ] 2.2 Retain cap and lease on set/readback/ownership failure.
- [ ] 2.3 Preserve exact start-operation tracking for lost/delayed start response.
- [ ] 2.4 Apply the same cleanup/cap rules to Mac and Cloud Shell dispatch.
- [ ] 2.5 Keep production VM lifecycle unchanged.

## 3. Offline Tests

- [ ] 3.1 Mock acquire -> verify -> set -> readback -> start ordering.
- [ ] 3.2 Mock failed set/readback and ownership mismatch with no start.
- [ ] 3.3 Mock controller-death/IAP-never-ready behavior with cap already armed.
- [ ] 3.4 Mock lost start response, delayed start, and ambiguous stop.
- [ ] 3.5 Mock confirmed TERMINATED -> clear/readback -> release.
- [ ] 3.6 Mock failed clear/readback retaining cap and lease.
