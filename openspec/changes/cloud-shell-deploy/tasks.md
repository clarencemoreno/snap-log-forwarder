# Tasks: Cloud Shell Deployment

## 1. Wrapper

- [x] Add `deploy/cloud-shell-deploy.sh` with exact-SHA, environment, host,
  tool, GCP-authentication, and remote-systemd preflight.
- [x] Build and test the selected merged SHA from a clean archive and emit a
  trusted prebuilt manifest.
- [x] Require `deploy.sh --dry-run` before the optional live path.
- [x] Add explicit production confirmation and a durable evidence-bucket gate.
- [x] Invoke the existing deploy scripts for live transfer and installation;
  do not duplicate locking, swap, or rollback logic.
- [x] Verify the running binary checksum and a post-deploy Cloud Logging
  record.
- [x] Add a `make deploy-cloud-shell` entrypoint and document the staging,
  dry-run, and production commands.

## 2. Validation

- [x] Add focused wrapper tests for malformed input, production confirmation,
  evidence requirements, and read-only dry-run behavior.
- [x] Prove the Make entrypoint uses a build/test/manifest dry-run without
  `gcloud compute scp` mutation.
- [ ] Run the command end-to-end against staging after the required VM, IAM,
  service, install directory, lock directory, and evidence bucket are confirmed.
- [ ] Record staging `/proc/<MainPID>/exe` and Cloud Logging acceptance evidence.
- [ ] Repeat on the approved production target before enabling routine operator
  use.
