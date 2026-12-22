## ADDED Requirements

### Requirement: Shared compiler VM reservation

The staging wrapper SHALL use the Titan-Infra shared VM reservation before any compiler VM lifecycle mutation and SHALL NOT assume ownership of a running VM.

#### Scenario: Contention
- **WHEN** a reservation cannot be acquired or verified
- **THEN** the wrapper fails closed and does not mutate the compiler VM.

#### Scenario: Read-only dry run
- **WHEN** dry-run-only is selected
- **THEN** no VM start, stop, scheduling, shutdown timer or reservation mutation occurs
- **AND** a stopped VM is reported as an unmet remote-preflight prerequisite.

#### Scenario: Staging completion
- **WHEN** an owned live staging run completes successfully
- **THEN** the wrapper stops the VM and releases the exact reservation only after termination and scheduling checks
- **AND** failed or ambiguous runs retain the reservation for reconciliation.
