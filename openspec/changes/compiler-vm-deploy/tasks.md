# Tasks: Compiler-VM Deployment

## 0. Design Decisions

- [x] 0.1 Record the deployment orchestration decision and revisit triggers (see `design.md`, D-1/D-2/D-3). GitHub Actions deployment is deferred until a revisit trigger fires.

## 1. Deploy Scripts

- [ ] 1.1 Write `deploy.sh` (runs on the compiler VM; argument = merged SHA): verify the SHA is an ancestor of `origin/main` (`git merge-base --is-ancestor <sha> origin/main`) and refuse to deploy unmerged commits, then checkout, `cargo test -- --test-threads=1`, `cargo build --release`, `sha256sum`, `scp` binary + checksum to the trader VM over the internal VPC IP, invoke remote `install.sh`, append result to `deploy.log`.
- [ ] 1.2 Write `install.sh` (runs on the trader VM): `sha256sum -c` verify, stop via `systemctl stop` with the unit configured `KillSignal=SIGINT` (the app handles only SIGINT — `tokio::signal::ctrl_c`), drain timeout, atomic swap keeping `.prev`, start, health check, automatic rollback to `.prev` on failure.
- [ ] 1.3 Document required environment (VM hostnames/IPs, service names, drain timeout, health-check command, `KillSignal=SIGINT` unit setting) in the script headers; no secrets in the repo — the trader-VM SSH key lives only on the compiler VM.

## 2. Nightly Pre-Build (optional, deferred until 1.x proven)

- [ ] 2.1 Add a `systemd` timer on the compiler VM that runs the build-and-publish half of `deploy.sh` nightly during idle hours, so the daytime deploy is a verified swap only.

## 3. Evidence

- [ ] 3.1 Dry-run `deploy.sh` against the trader VM from a non-production SHA; record SHA, checksums, health-check result, and rollback test in this file.
