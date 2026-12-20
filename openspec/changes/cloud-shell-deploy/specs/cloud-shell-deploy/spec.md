# ADDED Requirements

## Requirement: Cloud Shell Deployment Wrapper

The project SHALL provide a `make deploy-cloud-shell` entrypoint that wraps the
existing `deploy.sh` and `install.sh` workflow from Google Cloud Shell without
duplicating installer behavior.

### Scenario: Exact merged SHA and explicit environment are required

- **WHEN** an operator omits the SHA or environment, supplies a shortened SHA,
  or selects an unknown environment
- **THEN** the wrapper exits before contacting a runtime VM

### Scenario: Production requires explicit confirmation

- **WHEN** the selected environment is production
- **THEN** the command requires both `--confirm-production` and an interactive
  `DEPLOY` confirmation before any live deployment

### Scenario: Runtime preflight leaves the VM unchanged

- **WHEN** the wrapper starts
- **THEN** it verifies the IAP route, exact systemd `ExecStart`, SIGINT drain
  signal, install directory, and installer lock directory without stopping or
  modifying the service

### Scenario: Build and dry-run precede live deployment

- **WHEN** preflight succeeds
- **THEN** the wrapper builds and tests the exact merged SHA from a clean
  archive, emits a trusted prebuilt manifest, and invokes the existing deploy
  path in dry-run mode before it can contact the VM for installation

### Scenario: Existing installer remains authoritative

- **WHEN** a live deployment is requested
- **THEN** the wrapper passes the verified prebuilt artifact to the existing
  `deploy.sh`; checksum validation, remote staging, locking, SIGINT drain,
  atomic swap, and rollback remain owned by the existing scripts

### Scenario: Live evidence is durable

- **WHEN** a live Cloud Shell deployment is attempted
- **THEN** an evidence bucket is required, and success is not reported unless
  sanitized deployment evidence is uploaded after runtime acceptance

## Requirement: Cloud Shell Runtime Acceptance

The wrapper SHALL verify the deployed process and delivery after the installer
reports success.

### Scenario: Running binary matches the selected artifact

- **WHEN** the installer reports `rollback=none`
- **THEN** the wrapper verifies systemd is active and the SHA-256 of
  `/proc/<MainPID>/exe` equals the selected manifest artifact digest

### Scenario: A post-deployment log is observed

- **WHEN** the running binary matches
- **THEN** the wrapper waits for and verifies a Cloud Logging record written
  after the deployment timestamp

### Scenario: Unknown or failed acceptance is not success

- **WHEN** the process checksum or post-deployment log check fails
- **THEN** the wrapper exits nonzero, records failure evidence, and does not
  claim a successful deployment
