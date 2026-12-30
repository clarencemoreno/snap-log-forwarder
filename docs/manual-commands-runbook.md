# Manual Commands Runbook — staging VM operations

Lessons from the Phase 2 evidence re-runs (Dec 2026). For the
deploy pipeline itself see `docs/deploy-runbook.md`; for the
authoritative task list see
`openspec/changes/provision-cloud-shell-runtime-contract/tasks.md`.

## Ground rules

- **Cloud Shell is the builder/orchestration host.** Builds run
  there; `titan-compiler-vm` is the staging *target* only. Never
  create new VMs.
- **IAP tunnel only.** Direct SSH is firewalled off. All VM access
  is `gcloud compute ssh --tunnel-through-iap`.
- **No provisioning via command line.** Only reviewed scripts
  (`deploy/provision.sh`, `deploy/phase2-rerun.sh`). A missing tool
  is a blocker, not an ad-hoc `apt`/`rustup` fix.
- **Staging only:** every use of `titan-compiler-vm` ends with the
  VM verified `TERMINATED`. Production (`portfolio-manager-rust`)
  is the opposite — its VM stays `RUNNING`; only the service is
  stopped/restarted by `deploy/install.sh`.
- **Evidence or it didn't happen.** A task is only checked off with
  a retrievable artifact (saved output or GCS evidence bundle path).

## The reservation helper

The helper is `scripts/compiler_vm_reservation.py` in the
`clarencemoreno/titan-infra` repository. It is not removed by current
snap-log-forwarder releases.

The authoritative local checkout is `/Users/clycesbon/code/projects/titan-infra-main`
when present; `/Users/clycesbon/code/projects/titan-infra` is not guaranteed
to be a Git checkout or to match `origin/main`.

Mutating staging work runs inside an owned reservation session
(Titan-Infra `compiler_vm_reservation.py`, PR #25). The helper is
auto-detected from common Titan-Infra checkout locations; an
explicit export still wins:

```bash
export COMPILER_VM_RESERVATION_HELPER=/path/to/titan-infra/scripts/compiler_vm_reservation.py
```

`acquire` prints an identity: `<32-hex run-id> <generation>`.
`verify` and `release` **require** `--run-id` and `--generation` —
calling them bare fails with `invalid reservation identity`.
`phase2-rerun.sh` captures and persists the identity
(`evidence/phase2-rerun/.reservation-identity`) so `stop` can
release it.

If a run fails after acquiring, the reservation is **held** (900s
TTL) and the VM may be `RUNNING`. Release it manually before
retrying — do not retry blindly:

```bash
python3 "$HELPER" release --app snap \
  --run-id <32-hex> --generation <number>
```

## SSH user

`SNAP_SSH_USER` defaults to the OS Login POSIX username derived from
the active account (email with `@` and `.` replaced by `_`), the same
derivation `phase2-rerun.sh` and `cloud-shell-deploy.sh` use. Export
it only to override. The deploy wrapper fails fast if the
pre-authorized SSH key is missing; set `SNAP_SSH_KEY_FILE` (e.g.
`$HOME/.ssh/google_compute_engine`) when the default
`$HOME/.ssh/id_ed25519` is absent.

## Phase 2 evidence re-runs

One-line make targets (defaults in `deploy/phase2-rerun.sh`):

```bash
make phase2-acquire    # 2.1 reservation
make phase2-start      # start VM (clears stale termination schedule)
make phase2-baseline   # 0.3a post-provisioning baseline
make phase2-provision  # 2.2 provision.sh
make phase2-verify     # 2.2a / 2.3 checks
make phase2-preflight  # 2.4 --preflight-only
make phase2-dryrun     # 2.5 dry-run
make phase2-stop       # stop, verify TERMINATED, release reservation
# or: make phase2-all
```

Notes:

- Preflight-only and dry-run **bypass** the wrapper's reservation
  acquisition and require an already-`RUNNING` VM — acquire and
  start manually first (or use `phase2-all`).
- Preflight/dry-run are read-only: no build transfer, no service
  stop/restart, no config change. Compilation happens on Cloud
  Shell, never on the VM.
- `phase2-stop` polls until `TERMINATED` (the wrapper's `finish()`
  does not verify this yet — task 2.5d) and only then releases.
- If a step fails mid-sequence, the VM stays `RUNNING` and the
  reservation stays held. Run the remaining steps individually
  rather than re-running `phase2-all` (it would try to acquire a
  held reservation).

## Tooling

- `make bootstrap` installs `shellcheck` if missing (brew on
  macOS, apt-get on Linux); `make deploy-lint` depends on it.
- `make deploy-cloud-shell` runs `cloud-shell-setup` first, which
  installs missing tools on Cloud Shell.
- `deploy/phase2-rerun.sh` must be executable (mode `100755`); the
  Makefile invokes it via `bash` so the exec bit is not
  load-bearing.

## Failure playbook

| Symptom | Meaning | Action |
|---|---|---|
| `COMPILER_VM_RESERVATION_HELPER must point at…` | Helper not found | Clone Titan-Infra; auto-detection covers common locations |
| `invalid reservation identity` | `verify`/`release` called without `--run-id`/`--generation` | Pass the identity printed by `acquire` |
| `reservation operation failed (1); lock may be held` | Reservation still held from a failed run | `verify` with the old identity; release it; then re-run |
| `SNAP_SSH_USER is required` | No SSH user set | Defaults to the OS Login username derived from the active account; export to override |
| VM not `TERMINATED` after stop | Shutdown unconfirmed | Poll `gcloud compute instances describe … --format='value(status)'`; retain reservation |
