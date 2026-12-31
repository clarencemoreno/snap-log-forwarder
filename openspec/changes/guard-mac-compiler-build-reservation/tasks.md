# Tasks: Guard Mac Compiler Build Reservation

All tasks are implementation tasks. No live VM action is authorized by this
change.

## 1. Design and Refactor

- [ ] 1.1 Define one shared guarded wrapper order for lease, lifecycle, build,
  deploy, cleanup, and release.
- [ ] 1.2 Remove Mac remote build calls that occur before reservation acquisition.
- [ ] 1.3 Add a platform-specific artifact preparation hook without duplicate
  reservation acquisition.
- [ ] 1.4 Keep standalone preflight/dry-run read-only and artifact-dependent.

## 2. Reservation and Lifecycle

- [ ] 2.1 Refuse Titan-Trader ownership or unowned RUNNING VM without remote writes.
- [ ] 2.2 Verify exact app/run/generation/VM identity before start/build/deploy.
- [ ] 2.3 Use per-run remote paths and never delete or reuse an arbitrary checkout.
- [ ] 2.4 Stop attribution/cleanup ambiguity must retain lease and cap.

## 3. Tests

- [ ] 3.1 Mock Mac live TERMINATED flow: acquire -> start -> build -> deploy.
- [ ] 3.2 Mock competing-owner and unowned-RUNNING refusals.
- [ ] 3.3 Mock standalone preflight/dry-run with zero shared-VM mutations.
- [ ] 3.4 Mock lost ownership and build failure before later writes/deploy.
- [ ] 3.5 Verify no duplicate lease acquisition across Mac/Cloud Shell paths.
