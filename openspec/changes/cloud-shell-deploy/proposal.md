# Change: Cloud Shell Deployment Orchestration

## Why

`snap-log-forwarder` currently requires an operator to assemble several manual
steps around `deploy.sh` and `install.sh`: select the SHA, validate the IAP
route, build and test, create or verify an artifact, deploy, inspect runtime
state, and preserve evidence. The current trust model deliberately keeps
deployment capability out of third-party CI. A Google Cloud Shell wrapper can
automate the process while retaining operator identity and explicit production
authorization.

## What Changes

- Add a single executable script, `deploy/cloud-shell-deploy.sh`, intended to
  run from Google Cloud Shell.
- Support explicit `--sha <40-hex-sha>` and
  `--environment <staging|production>` arguments. No target project, zone, VM,
  service, install directory, EnvironmentFile, or deploy user is selected only
  by inference. Staging defaults must match `deploy/provision.sh`; production
  retains its separate service contract.
- Add a preflight phase that:
  - verifies the Cloud Shell host is Linux x86-64;
  - verifies required tools and active GCP authentication;
  - verifies the exact SHA is an ancestor of `origin/main`;
  - checks the selected target VM, zone, and project;
  - proves the IAP route with a non-mutating `hostname` command;
  - queries the remote unit and validates `ExecStart`, `KillSignal`, and stop
    timeout;
  - checks required install and lock directories without changing runtime
    state.
- Add a clean build phase that creates an isolated archive of the selected SHA,
  runs tests serially, builds the release binary, and emits the trusted manifest
  with `deploy/make-build-manifest.sh`.
- Run a non-transporting dry-run before any live deployment and display the
  exact SHA, checksum, project, zone, VM, environment, and previous running
  binary checksum.
- Require a typed confirmation:
  - staging asks for explicit confirmation;
  - production additionally requires `--confirm-production` and rejects
    unattended execution by default.
- Invoke the existing `deploy/deploy.sh` with `PREBUILT_BIN`,
  `PREBUILT_MANIFEST`, `SSH_TRANSPORT=gcp_iap`, and explicit target variables.
  The wrapper must not duplicate installer or rollback logic.
- Add a verification phase that checks systemd state, compares the manifest
  checksum with `/proc/<MainPID>/exe`, reads only `CHECKPOINT_PATH` from the
  EnvironmentFile referenced by the selected systemd unit, confirms checkpoint
  advancement, and queries Cloud Logging for a post-deployment record.
- Write a timestamped evidence bundle containing commands, sanitized output,
  SHA, artifact checksum, target identity, deploy result, and verification
  status. Cloud Shell is ephemeral, so the script uploads the bundle to an
  explicitly configured evidence bucket or writes it to another approved
  durable destination.

## Trust and Permission Boundaries

- Authentication comes from the operator's existing Cloud Shell Google identity
  through short-lived ADC; the script must not create, download, or store a
  service-account JSON key.
- The operator must have only the required VM, IAP, OS Login, log-read, and
  evidence-bucket permissions. Project Owner is not a script requirement.
- The script reads only the `CHECKPOINT_PATH` assignment from the selected
  EnvironmentFile using privileged, non-evaluating parsing. It never prints or
  uploads other EnvironmentFile values, tokens, or credential material.
- The script passes no secret values through command-line arguments.
- Runtime service configuration, IAM, and Terraform-owned resources remain
  outside this change.

## Decisions

- **D-1: Cloud Shell is an orchestrator, not a new installer.** Existing
  `deploy.sh` and `install.sh` remain the only checksum, transfer, locking,
  atomic-swap, and rollback implementation.
- **D-2: Production is intentionally interactive.** Automatic production from a
  cron, unattended shell, or Cloud Shell job is out of scope.
- **D-3: One explicit target map is authoritative.** Environment-to-project,
  zone, VM, service, install path, EnvironmentFile, and Cloud Logging name
  mappings are checked-in and versioned. Staging matches the staging
  provisioner, production keeps its own contract, and the script rejects
  unknown or incomplete mappings.
- **D-4: Dry-run is mandatory.** A live deployment cannot run unless the same
  selected SHA and artifact complete the local and preflight checks first.
- **D-5: Evidence must survive the session.** Operator log files remaining only
  in Cloud Shell are insufficient deployment evidence.

## Required Capabilities

### New Capabilities

- `cloud-shell-deploy`: operator-run, preflighted, approval-confirmed deployment
  from Google Cloud Shell through the existing IAP path.
- `durable-deploy-evidence`: retention of sanitized deployment and acceptance
  records outside the ephemeral Cloud Shell filesystem.

### Modified Capabilities

- `deployment-workflow`: The direct compiler-VM workflow remains supported,
  while Cloud Shell can execute the same verified scripts with explicit
  target selection and acceptance checks.

## Acceptance

- An unmerged, abbreviated, or malformed SHA is rejected.
- The script refuses to run without the expected Linux x86-64 environment and
  required GCP identity/tooling.
- A failed IAP route, service precondition, build, test, manifest check, or
  dry-run leaves the runtime VM untouched.
- Production cannot proceed without interactive confirmation and
  `--confirm-production`.
- The script invokes the existing deploy scripts rather than maintaining a
  parallel binary-swap implementation.
- The running process checksum and a fresh Cloud Logging record match the
  selected artifact after deployment.
- No secret value is printed to terminal output or included in evidence.
- Sanitized evidence is durably stored before the script reports completion.
- Ambiguous installer outcomes preserve remote staging and are reported as
  requiring operator investigation.

## Impact

- **New code**: `deploy/cloud-shell-deploy.sh` plus focused shell tests.
- **Documentation**: Cloud Shell preflight, IAM, confirmation, verification,
  evidence-retention, and recovery instructions.
- **Infrastructure prerequisite**: an approved evidence bucket or equivalent
  destination; no change to runtime VM or application provisioning is required
  by this proposal.
- **No application behavior change**: logging, checkpointing, credentials, and
  runtime semantics remain unchanged.
- **Rollout phase**: prove the wrapper against staging before allowing the
  production target map.
