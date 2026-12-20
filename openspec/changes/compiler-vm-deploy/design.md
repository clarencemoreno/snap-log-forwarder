# Design: Deployment Orchestration Decision Record

## Context

Two Linux VMs on GCP: a compiler VM (4 vCPU, build + test + staging) and a trader VM (free-tier e2-micro, 1 GB, runtime). Application deploys follow merged PRs to `main`. The question raised repeatedly in review: should GitHub Actions (GA) orchestrate compilation and deployment?

## Decision

**No GA for deployment. Deploy from the compiler VM using `deploy.sh` + `install.sh`; the transport is the IAP tunnel (`gcloud compute ssh/scp --tunnel-through-iap`) — the runtime VM has no reachable plain SSH. Internal VPC SSH remains a sanctioned route only where the network topology actually provides it (see the spec).** GA remains available only for pull-request checks, as a separate, later decision (see `typed-error-classification` and the deferred CI workflow).

## Alternatives considered (and why each is deferred, not ignored)

| Alternative | What it adds | Why deferred |
|---|---|---|
| GA workflow triggering SSH deploy from GitHub-hosted runners | One-click deploys, cloud audit trail | Requires exposing the VM to inbound SSH from GitHub IPs or chasing IP allowlists; stores a long-lived SSH key in GitHub Secrets. Blast radius of a secret leak = the machine. Solvable with Workload Identity Federation, but that complexity is unjustified at this cadence. |
| GA self-hosted runner on the compiler VM | Same trigger convenience, outbound-only | Adds runner lifecycle management (registration, updates, labels) to a box that a human already SSHes into. The runner's only unique value is *triggering*, which a human or cron already provides. Violates automate-last: the deploy process is not yet written as scripts. |
| GCS bucket as deploy intermediary (pull-based) | Decoupled push/pull, cheap audit | Genuinely useful later, and compatible with this decision (the trader VM timer could pull from GCS instead of receiving an `scp`). Deferred because direct compiler→trader `scp` over the VPC is simpler and has one fewer moving part today. |
| Workload Identity Federation (GA ↔ GCP, short-lived credentials) | The long-term "correct" answer for GA→GCP auth | Endgame, not now. When GA is adopted for real workloads, WIF replaces stored keys. This decision does not block it: scripts map 1:1 onto workflow jobs. |

## Revisit triggers (any one reopens D-1)

1. Deploy cadence grows beyond roughly weekly, or multiple humans deploy independently.
2. A second application joins the pipeline (shared orchestration starts to pay off).
3. Compliance or audit requirements demand machine-readable deploy records beyond `deploy.log`.
4. The compiler VM becomes unavailable or is retired.

Until a trigger fires, suggestions to add GA deployment should cite which trigger has fired.

## Consequences

- **Positive**: zero inbound ports; no secrets in GitHub; free-tier economics untouched; the deploy procedure is proven as scripts before any automation wraps it.
- **Negative / accepted risks**: no automated PR-time checks (human review is the gate); deploys are manual until a nightly timer is added; audit trail is a log file, not a platform.
