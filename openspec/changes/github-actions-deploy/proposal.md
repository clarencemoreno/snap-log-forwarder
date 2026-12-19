# Change: GitHub Actions Deployment Orchestration

## Why

`snap-log-forwarder` has a tested, manual deployment path based on
`deploy/deploy.sh` and `deploy/install.sh`, but it still requires an operator
on the compiler VM to build, transfer, install, verify, and preserve evidence.
The repository needs an optional reviewed CI/CD path that automates those
repeatable steps without giving GitHub a long-lived SSH key or static GCP
service-account credential.

This proposal uses GitHub Actions only as an orchestrator. The existing scripts
remain responsible for merged-SHA provenance, artifact verification, remote
staging, checksum validation, locking, graceful service drain, atomic swap, and
rollback. Production deployment must remain approval-gated.

## What Changes

- Add a manually dispatched deployment workflow that accepts an exact 40-character
  merged commit SHA and a target environment.
- Add protected GitHub Environments for staging and production. Production
  requires explicit reviewer approval and must prevent concurrent deployments.
- Use GitHub OpenID Connect and GCP Workload Identity Federation to authenticate
  a dedicated deployment service account. No SSH key, service-account JSON key,
  or GCP access token is stored in GitHub.
- Build on a clean Linux x86-64 GitHub runner:
  - verify the requested SHA is reachable from `origin/main`;
  - run `cargo test --locked -- --test-threads=1`;
  - run the release build;
  - create the binary manifest with
    `deploy/make-build-manifest.sh`;
  - verify the manifest, digest, architecture, and ELF executable type;
  - upload the binary and manifest as immutable workflow artifacts.
- Add a deployment job that downloads the exact build artifacts and invokes
  `deploy/deploy.sh` through `SSH_TRANSPORT=gcp_iap`. The workflow must set an
  explicit project, zone, instance, install directory, service, and
  `REMOTE_SUDO` value; it must not infer the production target.
- Add an acceptance step that:
  - confirms `systemctl is-active`;
  - compares the deployed SHA-256 with `/proc/<MainPID>/exe`;
  - confirms the service checkpoint advances;
  - queries Cloud Logging for a fresh record after the deployment timestamp;
  - fails the workflow if any acceptance check fails.
- Upload the deployment audit, installer output, SHA, checksum, target identity,
  and verification results as workflow artifacts.
- Add a separately authorized rollback dispatch that uses a previously verified
  artifact and reruns the same approval, install, and acceptance gates.

## Trust and Permission Boundaries

- WIF is bound to repository `clarencemoreno/snap-log-forwarder` and the
  appropriate environment/ref subject.
- The deployment service account is VM-scoped and receives only the permissions
  required for Compute metadata reads, IAP tunneling, OS Login, and deployment
  verification.
- The deployment identity must not receive Secret Manager access, project-wide
  Compute Admin, or permission to alter Titan-Trader runtime configuration.
- GitHub receives no `/etc/snap/env` contents, runtime secret values, or
  production ADC file.
- The deployment service account may invoke privileged operations only through
  the already-reviewed `REMOTE_SUDO=sudo -n` commands inside `install.sh`.

## Decisions

- **D-1: Existing deploy scripts remain authoritative.** The workflow must not
  duplicate checksum verification, staging permissions, install locking, drain
  checks, atomic replacement, or rollback logic.
- **D-2: Deployment starts as manual dispatch.** Automatic deployment on every
  `main` push is out of scope until staging and production workflow evidence is
  accepted.
- **D-3: Production is approval-gated.** A successful test/build job never grants
  authority to deploy production without the protected-environment review.
- **D-4: One commit produces one immutable artifact.** The deploy job cannot
  rebuild from a mutable checkout; it consumes the verified artifact from the
  current workflow run.
- **D-5: Acceptance, not process exit alone, defines success.** The install may
  report success, but the workflow remains failed until runtime-binary and
  Cloud Logging evidence is collected.

## Required Capabilities

### New Capabilities

- `github-actions-deploy`: WIF-authenticated, approval-gated deployment of a
  verified merged-SHA artifact through the existing IAP installer path.
- `deploy-acceptance-evidence`: machine-verifiable runtime and log-delivery
  evidence required before reporting deployment success.

### Modified Capabilities

- `deployment-workflow`: The operator command remains supported, while an
  explicitly selected CI workflow can execute the same deployment boundary.

## Acceptance

- An unmerged SHA is refused before a GCP connection is attempted.
- A workflow using a long-lived SSH key or GCP JSON key is rejected by review.
- Staging cannot deploy concurrently with itself or production with itself.
- Production cannot run without the required environment approval.
- The deployed `/proc/<MainPID>/exe` checksum equals the workflow manifest.
- A fresh post-deployment Cloud Logging record is verified.
- Failed installation retains the existing rollback and ambiguous-outcome
  behavior from `install.sh` and `deploy.sh`.
- The workflow artifact contains a reconstructable audit for SHA, checksum,
  target, approver, installer result, and acceptance evidence.

## Impact

- **New code**: one GitHub Actions workflow and narrowly scoped workflow
  helpers, if needed for acceptance evidence.
- **Infrastructure prerequisite**: WIF pool/provider, dedicated GCP deployment
  service account, VM-scoped IAP/OS Login grants, and protected GitHub
  Environments.
- **No application behavior change**: runtime ingestion, batching, credentials,
  checkpoints, and log mapping remain unchanged.
- **Rollout phase**: implement and prove staging first. Production and automatic
  `main` triggers remain separate authorization gates.
