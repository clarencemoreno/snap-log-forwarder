# Tasks: MVP Manual Staging Deployment

## 1. Specification

- [ ] 1.1 Add `make mvp` to the proposed entry-point contract without
  implementing scripts or Makefile changes.
- [ ] 1.2 Define the fixed VM, project, zone, 30-minute cap, staging service,
  EnvironmentFile, install directory, build folder, quick-test command, and
  five-minute canary timeout.
- [ ] 1.3 Define exact-SHA clone/build behavior with no floating
  branch or latest resolution.
- [ ] 1.4 Define canary and checkpoint acceptance gates.
- [ ] 1.5 Define service-first, VM-second cleanup and verification for success,
  failure, and abort.

## 2. Explicit Exclusions

- [ ] 2.1 Confirm that reservation/lease logic is not part of this MVP.
- [ ] 2.2 Confirm that evidence upload is not part of this MVP.
- [ ] 2.3 Confirm that manifests and prebuilt artifacts are not part of this MVP.
- [ ] 2.4 Confirm that old-binary restore and rollback are not part of this MVP.
