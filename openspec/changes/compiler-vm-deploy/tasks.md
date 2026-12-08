# Tasks: Compiler-VM Deployment

## 0. Design Decisions

- [x] 0.1 Record the deployment orchestration decision and revisit triggers (see `design.md`, D-1/D-2/D-3). GitHub Actions deployment is deferred until a revisit trigger fires.

## 1. Deploy Scripts

- [x] 1.1 Write `deploy.sh` (runs on the compiler VM; argument = merged SHA): verify the SHA is an ancestor of `origin/main` (`git merge-base --is-ancestor <sha> origin/main`) and refuse to deploy unmerged commits, then checkout, `cargo test -- --test-threads=1`, `cargo build --release`, `sha256sum`, `scp` binary + checksum to the trader VM over the internal VPC IP, invoke remote `install.sh`, append result to `deploy.log`. *Evidence: `deploy/deploy.sh`; local harness scenarios T1 (unmerged refused) and T3/T4 pass.*
- [x] 1.2 Write `install.sh` (runs on the trader VM): `sha256sum -c` verify, stop via `systemctl stop` with the unit configured `KillSignal=SIGINT` (the app handles only SIGINT — `tokio::signal::ctrl_c`), drain timeout, atomic swap keeping `.prev`, start, health check, automatic rollback to `.prev` on failure. *Evidence: `deploy/install.sh`; harness scenarios T2 (checksum mismatch aborts, service untouched), T3 (health-check failure rolls back), T6/T6b (numeric and name-form KillSignal), T8/T9 (deactivating treated as pending; stuck drain aborts), and T10 (refused cleanup stop demands operator action), T11 (out-of-band deactivating waits for inactive), and T12 (rollback stops the failed process before restoring), and T13 (a unit arriving deactivating is never restarted on rollback), and T14 (gcp_iap transport uses gcloud with --tunnel-through-iap and requires GCP_PROJECT/GCP_ZONE), T15 (unit ExecStart mismatch aborts before the service is touched), and T16 (privileged ops route through REMOTE_SUDO while queries stay unprivileged), T17 (root-owned destination fails the prepared-file step before the service is stopped), T18 (symlinked staging base is refused with nothing transferred), T19 (held install lock produces a clean refusal, then the next deploy succeeds), T20 (invalid SSH_TRANSPORT is rejected before Cargo or any transport call, in live and dry-run), T21 (staging chmod failure aborts before any transfer), T22 (concurrent deploys to the same target with different staging roots serialize on the live-path-keyed lock), and T23 (interruption just before the final rename leaves an executable live binary and a `.prev` backup) pass; deploy.log records rollback=restored/none/first_install_stopped/failed via a single INSTALL_RESULT marker (112 harness checks pass).*
- [x] 1.3 Document required environment (VM hostnames/IPs, service names, drain timeout, health-check command, `KillSignal=SIGINT` unit setting) in the script headers; no secrets in the repo — the trader-VM SSH key lives only on the compiler VM. *Evidence: environment blocks and SIGINT note in both script headers.*

## 2. Nightly Pre-Build (optional, deferred until 1.x proven)

- [ ] 2.1 Add a `systemd` timer on the compiler VM that runs the build-and-publish half of `deploy.sh` nightly during idle hours, so the daytime deploy is a verified swap only.

## 3. Evidence

- [x] 3.0 Local harness (`deploy/tests/run_tests.sh`): stubbed ssh/scp/systemctl/cargo against a fake filesystem — 17/17 checks pass covering syntax, shellcheck (warnings), unmerged-SHA refusal, checksum-mismatch abort (service untouched), health-check-failure rollback to `.prev`, first-install failure leaves no broken binary serving, KillSignal mismatch aborts pre-stop, per-run staging isolation, and happy-path install with `.prev` retained and `deploy.log` audit entry.
- [ ] 3.1 Dry-run `deploy.sh` against the trader VM from a non-production SHA; record SHA, checksums, health-check result, and rollback test in this file.
