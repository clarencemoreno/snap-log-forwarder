## ADDED Requirements

### Requirement: Compiler-VM Deploy Path

Deployment to runtime VMs SHALL originate from the compiler VM via `deploy.sh`, using internal VPC SSH only. No component hosted by a third-party CI service SHALL hold credentials capable of reaching the runtime VMs while GitHub Actions deployment is deferred.

#### Scenario: Deploy from merged SHA
- **WHEN** an operator runs `deploy.sh <sha>` for a SHA merged to `main`
- **THEN** the compiler VM checks out that SHA, runs the test suite, builds the release binary, and transfers it with a checksum to the runtime VM

### Requirement: Checksum-Verified Atomic Swap with Rollback

The runtime VM SHALL verify the binary checksum before installation, install via an atomic swap that retains a `.prev` copy, and SHALL roll back to `.prev` automatically when the post-start health check fails.

#### Scenario: Health check failure triggers rollback
- **WHEN** the newly started binary fails its health check
- **THEN** the runtime VM restores `.prev`, restarts it, and reports the failed SHA without leaving the bad binary in place

#### Scenario: Checksum mismatch aborts install
- **WHEN** the transferred binary's checksum does not match
- **THEN** installation aborts before stopping the running service

### Requirement: Deploy Audit Log

Each deployment SHALL append SHA, timestamp, operator, checksums, health-check result, and rollback status to `deploy.log` on the compiler VM.

#### Scenario: Audit trail for a deploy
- **WHEN** a deploy completes or fails
- **THEN** `deploy.log` contains one entry recording the full outcome, sufficient to reconstruct what shipped when
