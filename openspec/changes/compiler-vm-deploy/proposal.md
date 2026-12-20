# Change: Compiler-VM Deployment (GitHub Actions Deployment Deliberately Deferred)

## Why

The project needs a deployment path from merged `main` to the target Linux VMs (compiler VM as staging/build box, trader VM as runtime box, GCP free-tier e2-micro). A decision is required on *how* CI/CD orchestrates the deploy, because GitHub Actions is the obvious-looking default and keeps being proposed.

This change records the decision explicitly so it is reviewed and settled, not re-litigated: **deployment runs from the compiler VM with plain scripts; GitHub Actions is not used for deployment at this time.**

Reasons:

- The compiler VM is already the build and test machine (Linux x86_64, sufficient RAM). A GitHub Actions self-hosted runner on that same box would add a GitHub-side moving part (registration tokens, runner updates, labels) whose only benefit is trigger convenience.
- Deploy cadence is low and the VM is idle most of the day. A single `deploy.sh` invoked by a human covers the entire pipeline with less machinery than any CI orchestration.
- Automation is the last step, not the first: the deploy procedure must be written and proven as scripts before any orchestrator wraps them. Wrapping an unwritten process in CI would automate the wrong thing.
- The free-tier constraint is unaffected either way: the runner would run on hardware we already own.

## What Changes

A **single, simplest deploy path** — one way, no alternatives kept live:

1. Human merges the PR to `main` (human review is the gate).
2. Operator (or a nightly `systemd` timer) runs `deploy.sh <sha>` **on the compiler VM**:
   - `git fetch && git checkout <sha>`
   - `cargo test -- --test-threads=1` and `cargo build --release` on the target platform
   - `sha256sum` of the produced binary
   - `scp` binary + `.sha256` to the trader VM over the IAP tunnel (`gcloud compute scp --tunnel-through-iap`) — the runtime VM has no reachable plain SSH; internal VPC SSH applies only where the topology provides it (no inbound internet exposure either way)
3. Trader VM `install.sh` (invoked by `deploy.sh`):
   - verify `sha256sum -c`
   - stop the service via systemd, configured with `KillSignal=SIGINT` so the stop triggers the forwarder's existing graceful drain (30 s timeout) — the app currently handles only SIGINT (`tokio::signal::ctrl_c`, `src/gcl.rs`); adding SIGTERM support is a separate future code change, not part of this deploy work
   - atomic binary swap keeping a `.prev` copy for rollback
   - start, health-check, and roll back to `.prev` on failure
4. `deploy.sh` SHALL verify the requested SHA is an ancestor of `origin/main` (`git merge-base --is-ancestor <sha> origin/main`) before building, so an unmerged commit can never be deployed.
5. `deploy.log` on the compiler VM records SHA, timestamp, operator, checksums, and result — the audit trail.

## Decisions

- **D-1: GitHub Actions is deferred, not rejected.** See `design.md` for the alternatives considered and the concrete triggers that would reopen this decision. While deferred, pull-request-time CI checks are also absent; human review plus `make test` and `openspec validate` are the accepted gates. This is a known, accepted risk.
- **D-2: One deploy path only.** No parallel GA-based path is maintained "just in case"; a second path would be an unaudited second way to ship.
- **D-3: Credentials stay on our VMs.** The trader-VM SSH key lives on the compiler VM, never in GitHub. Nothing in GitHub can log into any machine.

## Impact

- **New files**: `deploy.sh` (compiler VM), `install.sh` (trader VM), optional `systemd` unit + timer for the nightly pre-build.
- **No changes to**: application code, CI workflows (none exist), or the runtime behavior of the forwarder.
- **When GA is revisited** (per design.md triggers), these scripts become the workflow jobs nearly unchanged; no work is wasted.
