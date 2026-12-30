## ADDED Requirements

### Requirement: Fixed MVP Entry Point

The project SHALL define `make mvp` as the entry point for a manual staging
deployment started from the operator's Mac. The implementation SHALL use fixed
defaults and SHALL NOT resolve an unspecified "latest" release.

#### Scenario: MVP starts from the local Mac

- **WHEN** an operator runs `make mvp`
- **THEN** the flow targets project `portfolio-manager-485109`, zone
  `us-central1-a`, and VM `titan-compiler-vm`

#### Scenario: Full release SHA is recorded before deployment

- **WHEN** the MVP accepts a release
- **THEN** it pins one complete SHA and records that exact SHA
- **AND** it does not use a branch name or floating latest resolution

### Requirement: VM Hard Time Cap

The MVP SHALL arm VM poweroff protection before clone, build, install, test,
or canary work begins.

#### Scenario: Fixed 30-minute cap

- **WHEN** the VM is started
- **THEN** the MVP arms a poweroff timer for exactly 30 minutes before any
  deployment work

#### Scenario: Poweroff cannot be delayed past the fixed cap

- **WHEN** the operator aborts or any stage fails
- **THEN** service cleanup and VM stop occur even if the timer is not the
  mechanism completing the stop

### Requirement: Linux Build and Staging Install

The MVP SHALL compile and test on Linux in
`/tmp/snap-log-forwarder-mvp` and SHALL use the repository's staging runtime
contract.

#### Scenario: Quick tests and Linux release build pass

- **WHEN** build begins
- **THEN** the MVP runs `cargo test --locked -- --test-threads=1`
- **AND** it builds the Linux release binary
- **AND** build or test failure prevents installation

#### Scenario: Staging target contract is fixed

- **WHEN** the binary is installed
- **THEN** the service is `snap-log-forwarder-staging`
- **AND** the EnvironmentFile is
  `/etc/default/snap-log-forwarder-staging`
- **AND** the install directory is `/opt/snap-staging`

#### Scenario: Running process is healthy

- **WHEN** installation starts the staging service
- **THEN** the MVP requires systemd `active` state and any applicable quick
  smoke check to pass before canary generation

### Requirement: Canary and Checkpoint Acceptance

The MVP SHALL require both exact canary log delivery and checkpoint advancement.

#### Scenario: Exact canary is observed

- **WHEN** the MVP writes a unique canary record
- **THEN** it waits up to five minutes for the exact canary ID in Cloud Logging

#### Scenario: Checkpoint advances

- **WHEN** exact-ID canary delivery is observed
- **THEN** the MVP requires a pre-canary checkpoint capture and a post-canary
  checkpoint capture
- **AND** both captures SHALL be non-empty
- **AND** the post-canary value SHALL differ from the pre-canary value

#### Scenario: Missing or unchanged checkpoint fails acceptance

- **WHEN** either checkpoint capture is empty or `unavailable`
- **OR** the two captures are unchanged
- **THEN** the MVP reports canary/checkpoint acceptance failure
- **AND** it does not report deployment success

### Requirement: Service and VM Shutdown

The MVP SHALL stop the staging service before stopping the VM and SHALL verify
both stopped states.

#### Scenario: Normal success shuts down both resources

- **WHEN** all acceptance checks pass
- **THEN** the MVP stops `snap-log-forwarder-staging`
- **AND** verifies the service is stopped
- **AND** stops `titan-compiler-vm`
- **AND** verifies VM status `TERMINATED`

#### Scenario: Failure or abort reports and cleans up

- **WHEN** any stage fails or the operator aborts
- **THEN** the MVP stops `snap-log-forwarder-staging`
- **AND** stops `titan-compiler-vm`
- **AND** reports the failing stage
- **AND** does not continue to later deployment stages

### Requirement: MVP Scope Limit

The MVP SHALL NOT implement or depend on VM reservation, evidence upload,
prebuilt manifests, or old-binary rollback.

#### Scenario: Failure does not restore the old binary

- **WHEN** install, smoke, canary, checkpoint, or shutdown fails
- **THEN** the MVP performs stop-and-report cleanup only
- **AND** it SHALL NOT restore or reinstall the old binary
