# Deploy Runbook — snap-log-forwarder → trader VM

This is the operator procedure for the Cloud Shell deploy path (OpenSpec
changes `compiler-vm-deploy` and `provision-cloud-shell-runtime-contract`). The scripts do the heavy lifting; this runbook
is what a human does around them.

## Local Mac MVP (no VM launch in this phase)

The local-Mac MVP entry points use IAP and the explicit target map in
`openspec/changes/mvp-manual-deploy/local-mac-target-map.env`.

Read-only and host checks:

```bash
make mvp-mac-host-preflight
make mvp-mac-staging-preflight SHA=<full-40-hex-merged-sha>
make mvp-mac-staging-dry-run SHA=<full-40-hex-merged-sha>
make mvp-cleanup-status ENVIRONMENT=staging
make mvp-cleanup-status ENVIRONMENT=production
```

These commands do not launch `titan-compiler-vm`. Cleanup status uses read-only
GCE VM status and does not stop, start, or terminate a VM.

Common staging dispatch:

```bash
make mvp-deploy PLATFORM=mac ENVIRONMENT=staging SHA=<full-40-hex-merged-sha>
make mvp-deploy PLATFORM=mac ENVIRONMENT=staging SHA=<full-40-hex-merged-sha> LIVE=1
```

The default dispatch is read-only preflight plus dry-run. `LIVE=1` requires the
operator evidence bucket and reaches the live staging path. Production remains
refused by the dispatcher until tasks 2.7-2.10 and staging acceptance pass.

**Status (updated 2026-12-29, PR #62 open/unmerged):** Phase 1
preflight diagnostics is complete (PR #28, `cf3a9d7`). Tasks 2.6
and 2.7 are checked in `tasks.md` with Dec 26 evidence (live staging
deploy SHA `d229529f…`, canary SHA `74655ed5…`); 2.8 (forced
health-failure drill) has not run. Production has not been migrated.
The authoritative task list is
`openspec/changes/provision-cloud-shell-runtime-contract/tasks.md`;
`HANDOFF.md` is a snapshot, not the task list.
The Cloud Shell wrapper is the current deploy path; the direct
`deploy.sh`/`install.sh` path below remains independently runnable.

**Guardrails for all VM work:** `titan-compiler-vm` is the staging
target only (builds run on the invoking host, Google Cloud Shell).
Never create new VMs. All VM access is IAP-tunnel only
(`gcloud compute start-iap-tunnel`); direct SSH is firewalled off.
Provision only via reviewed scripts (`deploy/provision.sh`) — no
ad-hoc `apt`/`rustup` on the box. **Staging only:** any use of
`titan-compiler-vm` must end with the VM verified `TERMINATED`.
Production (`portfolio-manager-rust`) is the opposite: the VM stays
`RUNNING` — the service itself is intentionally stopped and
restarted by the transactional installer (`deploy/install.sh`); only
the VM must never be stopped as part of a deploy.

---

## 0. Prerequisites (one-time)

On the **invoking host** (Google Cloud Shell; `titan-compiler-vm` is the staging target, NOT the build host):

- Repo cloned; `origin` reachable; `cargo` toolchain working (`make test` green).
- SSH access to the runtime VM: **IAP tunnel only**
  (`SSH_TRANSPORT=gcp_iap`, the wrapper's required transport).
  Direct SSH is firewalled off — only `35.235.240.0/20` (IAP) may
  reach port 22. `TRADER_HOST` is the bare GCE **instance name** (not
  `user@host`); `GCP_PROJECT` + `GCP_ZONE` are required, and
  `SNAP_SSH_USER` defaults to the OS Login username derived from the
  active account (export to override).
- No deploy credentials live in this repo.
- `shellcheck` installed (`make deploy-lint` must pass). On a Google Cloud
  Shell, run `make cloud-shell-setup` once (or let `make deploy-cloud-shell`
  bootstrap it); the setup is idempotent and installs missing ShellCheck and
  Rust/Cargo packages.

Smoke-test the route before deploying:

```bash
export SSH_TRANSPORT=gcp_iap GCP_PROJECT=<project> GCP_ZONE=<zone> SNAP_SSH_USER=<posix-user>
gcloud compute ssh <instance> --project="$GCP_PROJECT" --zone="$GCP_ZONE" \
  --tunnel-through-iap --command "hostname"
```

On the **runtime VM** (trader VM, e2-micro), one-time:

- `/opt/snap` exists and is owned by the deploy user.
- The systemd unit exists with **`KillSignal=SIGINT`** (the app handles
  SIGINT, drains up to 30 s; SIGTERM would kill it mid-drain). `deploy.sh`
  verifies this at deploy time and aborts the deploy if it is wrong.

Reference unit (`/etc/systemd/system/snap-log-forwarder.service`):

```ini
[Unit]
Description=snap-log-forwarder
After=network-online.target

[Service]
ExecStart=/opt/snap/snap-log-forwarder
KillSignal=SIGINT
TimeoutStopSec=35
Restart=on-failure
EnvironmentFile=/etc/snap/env

[Install]
WantedBy=multi-user.target
```

`deploy.sh` does not manage env/secrets; `/etc/snap/env` is the operator's.

> **Path alignment is enforced, not advisory:** `install.sh` reads the unit's
> `ExecStart` path and **fails before stopping the service** if it does not
> exactly match `$INSTALL_DIR/$BINARY_NAME` (default `/opt/snap`). If the
> installed unit runs `/usr/local/bin/snap-log-forwarder`, either set
> `INSTALL_DIR=/usr/local/bin` or repoint the unit.
>
> **Permissions:** artifacts stage under `REMOTE_STAGING_ROOT` (default
> `/tmp/snap-deploy-staging`); the base is owner-checked, must not be a
> symlink, is created `0700` and the resulting mode is **re-verified** — a
> failed chmod or an unexpected mode aborts before any transfer — and each
> run gets a unique `mktemp` directory. On a **confirmed** outcome the run
> directory is removed; on an **unclear** outcome (installer crash/kill, lost
> connection — no result marker) it is **retained** for inspection and the
> audit records `rollback=unknown`; success is never claimed in that case.
> Installation is serialized by `install.sh` itself, which acquires the lock
> **in-process** (`flock` on an fd held by the installer shell — no re-exec,
> no sentinel) in a **fixed, administrator-owned** directory
> (`/run/lock/snap-deploy`, root-owned; provision once with
> `sudo install -d -o root -g root -m 0755 /run/lock/snap-deploy`), keyed by
> the **SHA-256 of the canonicalized live path** — so two deploys to the same
> target always serialize even with different staging roots. There is **no
> override**: `SNAP_DEPLOY_LOCK_DIR`, `SNAP_DEPLOY_LOCKED`, and
> `SNAP_DEPLOY_TEST_MODE` in the environment are refused before anything is
> touched; tests exercise the lock via a patched copy of the script, never
> via env. The lock is held through validation, preparation, swap, health
> check, and rollback; the kernel releases it when the holder exits (even on
> SIGKILL) and the lock file is kept. Under `REMOTE_SUDO` the lock file is
> root-owned `0666` (the deploy user can take the lock but cannot replace
> it); a failed lock-dir or lock-file preparation is fatal. Lock **refusal**
> is a confirmed no-op: `rollback=none`, staging cleaned. If `INSTALL_DIR` and service
> management require root, set `REMOTE_SUDO='sudo -n'` — it covers operations
> inside `INSTALL_DIR` (prepared-file `mktemp`/copy/chmod, backup hard link,
> swap renames), lock-dir/lock-file preparation, and systemctl state changes;
> queries and staging writes stay unprivileged. A root-owned destination that the deploy user cannot write
> fails the prepared-file step *before* the service is stopped, leaving it
> untouched.
>
> **Swap mechanics:** the backup is a **hard link** to the live inode
> renamed into `.prev` while the live path stays in place, and the new
> binary is swapped in with a single `mv -T` — so an interruption anywhere
> in the swap leaves an executable live binary. `mv -T` requires GNU
> coreutils (fine on Debian 13; BSD/macOS `mv` lacks `-T`).

---

## 1. Pick the SHA

Deploy only a SHA that is on `origin/main`. The script enforces this
(provenance gate) and refuses unmerged commits — you cannot bypass it, but
don't try.

```bash
git -C ~/snap-log-forwarder pull --ff-only origin main
git log --oneline -1 origin/main     # this SHA is the deploy target
```

### Prebuilt target-architecture artifacts (`PREBUILT_BIN`)

The default deploy path builds on the operator machine. For an amd64 runtime
that produces an unusable arm64 binary, so `deploy.sh` has an opt-in mode that
uses an artifact built on the target architecture instead (e.g. on
`titan-compiler-vm`):

1. Build on the builder and emit the trusted manifest **on the builder**:
   `deploy/make-build-manifest.sh <binary> <full-40-hex-sha> --out manifest.env`
   (records SHA-256, arch, OS, rustc/cargo versions, builder identity, test
   summary, elapsed times; refuses to run off Linux x86_64).
2. Copy the binary and manifest to the operator machine.
3. Deploy with the manifest pinned:
   ```bash
   PREBUILT_BIN=./snap-log-forwarder PREBUILT_MANIFEST=./manifest.env \
     make deploy-live SHA=<merged-sha> TRADER_HOST=<runtime-vm>
   ```

Verification before any transfer: the artifact and manifest are first copied
into a **private snapshot** (`umask 077`, `mktemp -d`), and only the snapshot
is validated and uploaded — the original path is never reopened afterwards, so
replacing it mid-run cannot affect the transfer. The manifest's `GIT_SHA` must
equal the resolved deploy SHA (and stay on `origin/main`), `ARTIFACT_SHA256`
must equal the snapshot's SHA-256, `ARCH`/`OS` must be `x86-64`/`Linux`, and
`file -b` (content only — a filename cannot spoof it) must report an ELF
64-bit x86-64 binary, and the **ELF header type gate** parses the header
bytes directly: only `ET_EXEC`, or `ET_DYN` with a `PT_INTERP` segment (PIE
executable), is accepted — relocatable objects (`.o`) and shared libraries are
rejected even if `file(1)` would describe them generically. Unknown manifest
keys, duplicate keys, and symlinked artifact/manifest are refused. The skipped local build is disclosed in the
deploy log (`PREBUILT_BIN mode: ... SKIPPED`). Test evidence for a prebuilt
deploy comes from the builder (`cargo test --locked -- --test-threads=1`
recorded in the manifest's `TESTS` field).
Harness coverage: T28–T37 (wrong SHA/digest/arch, missing manifest, filename
spoof against the real `file(1)`, ELF-type fixture matrix — `.o`/`.so`/
EXEC/PIE/wrong-arch header, dry-run with zero transport calls, happy path,
TOCTOU tamper-after-snapshot, rollback, ambiguous outcome).

## 2. Dry run (task 3.1)

```bash
cd ~/snap-log-forwarder
# ssh transport — only if external SSH is open (it is NOT for these VMs)
make deploy-dry-run SHA=<merged-sha> TRADER_HOST=<user@internal-ip>
# gcp_iap transport (exported first, per section 0)
export SSH_TRANSPORT=gcp_iap GCP_PROJECT=<project> GCP_ZONE=<zone> SNAP_SSH_USER=<posix-user>
make deploy-dry-run SHA=<merged-sha> TRADER_HOST=<instance-name>
```

The dry run verifies provenance, runs the test suite, builds release, and
computes the checksum — but does not transfer or touch the runtime VM.
Confirm the final line is `dry-run: would transfer …` and exit code is 0.

## 3. Live deploy

```bash
make deploy-live SHA=<merged-sha> TRADER_HOST=<user@internal-ip>   # ssh transport — only if external SSH is open (it is NOT for these VMs)
# or, with the gcp_iap transport exported (incl. SNAP_SSH_USER):
make deploy-live SHA=<merged-sha> TRADER_HOST=<instance-name>
```

### Preflight-only (non-mutating, Phase 1)

```bash
make deploy-cloud-shell SHA=<full-merged-sha> ENVIRONMENT=staging PREFLIGHT_ONLY=1
```

Runs the remote runtime-contract checks (unit, EnvironmentFile,
checkpoint, stop timeout, install_dir, lock_dir, kill_signal,
sudo_writable) and exits without starting the VM, arming a timer, or
changing anything. Requires an already-`RUNNING` VM and an owned
reservation session; save the diagnostic output as evidence (task
2.4). Preflight-only and dry-run bypass the wrapper's reservation
acquisition (`cloud-shell-deploy.sh:385-395`) — ownership is operator
discipline; no open task yet addresses reservation acquisition for
preflight/dry-run.

### Google Cloud Shell wrapper

Cloud Shell can automate the same reviewed path without giving CI a VM
credential:

```bash
make cloud-shell-setup
make deploy-cloud-shell SHA=<full-merged-sha> ENVIRONMENT=staging
```

To deploy the exact local `origin/main` SHA to staging without passing
`SHA` or `ENVIRONMENT`:

```bash
make deploy-cloud-shell-staging-main
```

### 2.6 Live staging deploy

Run only after the Phase 2 evidence re-run (tasks 0.3a, 2.1–2.5) and
with the VM stopped. The live wrapper acquires its own reservation,
starts the VM, arms the auto-stop timer, deploys, stops the VM, and
releases the reservation (polling until `TERMINATED`).

Preconditions:

```bash
git pull --ff-only
gcloud compute instances describe titan-compiler-vm \
  --project=portfolio-manager-485109 --zone=us-central1-a --format='value(status)'
# expect: TERMINATED
```

If a reservation is still held from an earlier session, release it
first (identity from `evidence/phase2-rerun/.reservation-identity`):

```bash
python3 "$COMPILER_VM_RESERVATION_HELPER" release --app snap \
  --run-id <32-hex> --generation <n>
```

Deploy (either form; the first uses the latest merged `main` SHA):

```bash
export SNAP_SSH_KEY_FILE=$HOME/.ssh/google_compute_engine SNAP_SSH_USER=clydemoreno_gmail_com
SHA=$(git rev-parse HEAD)
make deploy-cloud-shell SHA=$SHA ENVIRONMENT=staging
# or, equivalently:
make deploy-cloud-shell-staging-main
```

Both exports are required: Cloud Shell has no
`$HOME/.ssh/id_ed25519` (only the gcloud-managed
`google_compute_engine` key), and the inner `deploy.sh` requires
`SNAP_SSH_USER` for `gcp_iap` transport and refuses to guess it —
the wrapper's account-derived default does not cover the inner
deploy. Confirm `DEPLOY` promptly at the prompt, well within the
900s auto-stop. A failed run retains the reservation; release it
only with the exact `--run-id`/`--generation` from the held lock
object, after confirming the VM is `TERMINATED`.

Acceptance — all required:

- All six wrapper steps complete.
- `sha256sum /proc/<MainPID>/exe` equals the build manifest sha256.
- Checkpoint meta changed between the pre-deploy capture (task 1.1)
  and the post-deploy verification.
- Cargo works under the deploy user (the build step proves this).

Canary: step [6/6] generates its own uniquely identified synthetic
record, appends it to the watched source, and requires that exact
`canary_id` in Cloud Logging — no manual pre-step. A deploy with no
new source lines still fails by design if the canary is not
forwarded; do not relax the check.

### 2.8 Health-failure drill

One command (staging only), after `git checkout main && git pull`.
First pin the verified 2.6 artifact: the drill requires
`KNOWN_GOOD_SHA256` (64 lowercase hex) equal to both the running
process digest and the live binary digest. Source it from the 2.6
evidence bundle's `manifest.env` (`ARTIFACT_SHA256`, copied from the
build manifest by `upload_evidence`) — never hand-type it:

```bash
# 2.6 evidence bundle (local EVIDENCE_DIR or gs://.../<sha>/<timestamp>/):
MANIFEST_ENV=<path-to-2.6-evidence>/manifest.env   # or: gsutil cp gs://.../manifest.env .
export KNOWN_GOOD_SHA256="$(sed -n 's/^ARTIFACT_SHA256=//p' "$MANIFEST_ENV")"
[[ "$KNOWN_GOOD_SHA256" =~ ^[0-9a-f]{64}$ ]] || { echo "bad/missing ARTIFACT_SHA256 in $MANIFEST_ENV" >&2; exit 1; }
make drill-health-failure-staging
```

No `SNAP_SSH_*` exports needed: the key defaults to
`$HOME/.ssh/google_compute_engine` (falling back to
`$HOME/.ssh/id_ed25519`) and the SSH user is derived from the active
gcloud account (explicit exports still win).

It acquires the reservation (`--app snap`), sets and verifies an
independent GCE STOP cap (`--max-run-duration=900s` with
`--instance-termination-action=STOP`, confirmed via `describe` —
`maxRunDuration` is a Duration object with `seconds`/`nanos`, not a
scalar string; the reservation deadline is advisory, not an automatic
shutdown), starts the VM, resolves
staging config from the unit's effective `EnvironmentFiles` (never a
hardcoded env path or the VM project) as JSON data — parsed, never
sourced — runs `deploy.sh` directly with
`HEALTH_CHECK_CMD='false'`, then verifies forwarding resumed with a
canary appended as the service UID to the configured source (exact
Cloud Logging record + checkpoint reaching the canary's end byte),
then stops/releases. Evidence goes to a private `mktemp -d`
directory under `evidence/phase2-rerun/2.8-drill.XXXXXX/` (drill log
`drill.log`, deploy transcript `deploy.log`).

Pass criteria (all required, parsed only from this run's transcript):

- deploy exit non-zero, exact `install: health check failed for
  sha=<SHA>`, and `INSTALL_RESULT rollback=restored`
- service `ActiveState=active` with numeric nonzero `MainPID` before
  and after; SHA-256 of `/proc/<MainPID>/exe` (exactly 64 hex chars,
  captured with `pipefail`) identical before/after
- unit has exactly one approved staging `EnvironmentFile` (the
  `EnvironmentFiles=` suffix is parsed: path must match exactly and
  `ignore_errors` must be `no`) and a nonempty `User`; exact
  `sudo -n -l -u <runas> -- <absolute argv>` probes for each required
  invocation (root hash/systemctl/env/checkpoint, service-user
  canary) before the deploy; env parsed as data with no
  missing/duplicate keys, and `GCL_PROJECT_ID`/`GCL_LOG_NAME` match
  the approved staging sink
- canary ID (reservation run ID + random suffix) appended as the
  service UID with `O_APPEND|O_NOFOLLOW` (no `O_CREAT`) to the
  existing regular non-symlink source, fd device/inode verified
  against the pre-open file, prior final line newline-terminated
  valid JSON; the exact Cloud Logging record (canary ID +
  `labels.source` (the source basename) is present, and the checkpoint entry matching
  both source path and `file_id` (`st_dev:st_ino`) reaches the
  canary's end byte
- VM `TERMINATED`, termination time and max run duration both
  absent (a failed scheduling `describe` is an error, not empty
  output), reservation released with the exact run ID/generation

Fail-closed cleanup: the lease is re-verified before every
lifecycle/scheduling mutation, including the error trap. Cleanup
runs at most once — the EXIT trap never retries a release after a
failed cleanup. If the VM start result is uncertain (API accepted
but the response was lost), cleanup polls instance status and zonal
operations until the start is definitively complete (RUNNING) or
definitively failed (TERMINATED with no operation in flight) — a
first TERMINATED describe is not proof no start is queued — then
stops it if running/transitioning, skips the stop if already
TERMINATED, and retains the lease if unresolved. If a stop-cap
set/describe/verify fails, the drill inspects the VM and schedule
under the lease: if confirmed TERMINATED it clears the possibly
applied cap, verifies both schedule fields absent, then releases;
otherwise it retains lease + cap. If stop,
TERMINATED confirmation, scheduling clear, or release is uncertain,
the reservation is **retained** — do not force-release; reconcile
with the exact run ID/generation from the drill log first.
Limit: SIGKILL/host loss bypasses shell traps; the verified GCE
`--max-run-duration` STOP cap is the external bound in that case.
Debug fallback: run those steps manually in the same order — never
hold the drill reservation while invoking the wrapper, which
acquires its own.
After: the VM must be `TERMINATED` and the reservation released.
Save the full output to `evidence/phase2-rerun/2.8-drill.txt`
and commit it before checking off task 2.8.

To deploy the exact local `origin/main` SHA to production:

> **Prerequisite:** the unqualified target uses the wrapper's production
> defaults (`/opt/snap`, `/etc/snap/env`), which do **not** match the
> live production baseline (`/usr/local/bin`,
> `/etc/default/snap-log-forwarder`) — it will fail preflight until
> the production unit is migrated. Supply the overrides (or migrate
> the unit first):

```bash
INSTALL_DIR=/usr/local/bin ENV_FILE=/etc/default/snap-log-forwarder \
  make deploy-cloud-shell-production-main
```

Live staging uses the shared Titan-Infra compiler VM reservation. Set
`COMPILER_VM_RESERVATION_HELPER` to the reviewed Infra checkout's
`scripts/compiler_vm_reservation.py` after its Terraform-managed private
lock bucket and caller permissions have been approved and provisioned.

Preferred local checkouts:

- `/Users/clycesbon/code/projects/titan-infra-main` — the Git repository.
- A checkout of `clarencemoreno/titan-infra` with
  `scripts/compiler_vm_reservation.py` present at `origin/main`.

`/Users/clycesbon/code/projects/titan-infra` is only a container in the current
environment and is not guaranteed to be a Git checkout. Do not interpret a
missing helper there as a deleted file; fetch/checkout `origin/main` first.

```bash
COMPILER_VM_RESERVATION_HELPER=/path/to/titan-infra/scripts/compiler_vm_reservation.py \
  make deploy-cloud-shell-staging-main
```

The wrapper refuses an already-running compiler VM. After reserving
a stopped VM, it clears stale GCE scheduling, starts it, and schedules
the existing 900-second guest auto-stop (configurable within the shared
approved limit). It stops its owned VM on exit; successful release requires
verified termination and cleared scheduling. Failed/unknown outcomes retain
the reservation for manual reconciliation; do not blindly retry or remove
a lock based on elapsed time. Follow the Infra recovery contract.

With `DRY_RUN_ONLY=1`, no lock, start, stop, scheduling changes, or
poweroff timer are issued. Remote preflight requires an already-running
VM; a stopped VM yields an explicit error rather than waking it.

Live convenience targets default to GCS bucket
`titan-project-10122026-snap-deploy-evidence`. Override with:

```bash
SNAP_DEPLOY_EVIDENCE_BUCKET=<other-approved-bucket> \
  make deploy-cloud-shell-staging-main
```

For a non-mutating rehearsal that still validates gcloud/IAP, tests, build, and
manifest generation:

```bash
make deploy-cloud-shell \
  SHA=<full-merged-sha> \
  ENVIRONMENT=staging \
  DRY_RUN_ONLY=1
```

Production requires an explicit flag and a final interactive `DEPLOY` response.
**Prerequisite:** the wrapper's production defaults (`/opt/snap`,
`/etc/snap/env`) do **not** match the live production baseline
(`/usr/local/bin`, `/etc/default/snap-log-forwarder`) — supply
`INSTALL_DIR=/usr/local/bin` and `ENV_FILE=/etc/default/snap-log-forwarder`
(or migrate the unit first), or preflight will correctly fail:

```bash
SNAP_DEPLOY_EVIDENCE_BUCKET=<approved-bucket> \
  make deploy-cloud-shell \
    SHA=<full-merged-sha> \
    ENVIRONMENT=production \
    INSTALL_DIR=/usr/local/bin \
    ENV_FILE=/etc/default/snap-log-forwarder \
    CONFIRM_PRODUCTION=1
```

The wrapper fixes the target map (`staging` → `titan-compiler-vm`, `production`
→ `portfolio-manager-rust`). Its default runtime contract is environment
specific:

| Environment | Service | Install path | EnvironmentFile | Cloud Logging log |
| --- | --- | --- | --- | --- |
| staging | `snap-log-forwarder-staging` | `/opt/snap-staging` | `/etc/default/snap-log-forwarder-staging` | `snap-log-forwarder-staging` |
| production | `snap-log-forwarder` | `/opt/snap` | `/etc/snap/env` | `titan-trader-diagnostics` |

The staging values match `deploy/provision.sh`; production retains its
separate service contract. **Actual production baseline (captured
2026-12-23, `openspec/changes/provision-cloud-shell-runtime-contract/evidence/phase0.md`):** unit `snap-log-forwarder`,
`ExecStart=/usr/local/bin/snap-log-forwarder`,
`EnvironmentFiles=/etc/default/snap-log-forwarder`,
`TimeoutStopUSec=45s`, checkpoint
`/var/lib/snap-log-forwarder/checkpoints.json` — this differs from
the wrapper's production defaults above (`/opt/snap`, `/etc/snap/env`),
so production deploys must override `INSTALL_DIR`/`ENV_FILE` to match
the live unit, or the preflight will (correctly) fail. If overriding `SERVICE_NAME`, `INSTALL_DIR`,
`ENV_FILE`, or `GCL_LOG_NAME`, keep them consistent with the selected systemd
unit and its EnvironmentFile. Before building, the wrapper checks the
unit's `EnvironmentFiles` includes the selected file, along with `ExecStart`,
`KillSignal`, stop timeout, install directory, and lock directory. It then
always performs `deploy.sh --dry-run` before the live step. It builds in a
clean archive, uses a verified `PREBUILT_BIN` manifest, and leaves checksum
verification, locking, drain, atomic swap, and rollback to the existing
`deploy.sh`/`install.sh`.

After installation it verifies that the running `/proc/<MainPID>/exe` digest
matches the transferred artifact and waits for a post-deploy Cloud Logging
record. A live run requires `SNAP_DEPLOY_EVIDENCE_BUCKET`; sanitized logs and
the trusted manifest are uploaded there because Cloud Shell storage is
ephemeral. For checkpoint verification, the wrapper uses privileged `awk` to
read only the `CHECKPOINT_PATH` assignment from the selected EnvironmentFile;
it does not print or upload other environment values.

`deploy.sh` then performs, end to end:

1. Provenance gate (SHA must be an ancestor of `origin/main`).
2. Clean build from `git archive` of the SHA (working tree untouched).
3. `cargo test -- --test-threads=1` — deploy aborts if tests fail.
4. Release build; sha256 of the binary is logged.
5. Transfer to per-run staging dir on the runtime VM. `install.sh` acquires
   the install lock itself — in-process, `flock` on an fd keyed by a SHA-256
   of the canonicalized live path in the fixed administrator-owned directory
   (env overrides are refused) — and holds it through validation,
   preparation, swap, health check, and rollback; concurrent deploys to the
   same target serialize even with different staging roots; lock refusal is
   audited `rollback=none`, and an unclear outcome (crash or lost connection,
   no result marker) is audited `rollback=unknown` with the staging dir
   retained. A zero exit from the installer WITHOUT a valid result marker is
   also `rollback=unknown` — success is never claimed on faith.
6. Remote `install.sh`: verifies checksum **before** touching the service,
   validates `KillSignal`, drains via `ActiveState=inactive` gate, backs up
   the live binary by hard link to `.prev` and swaps with `mv -T`, starts,
   health-checks, and rolls back with `rollback=<outcome>` auditing on any
   failure.

Success looks like a `deploy OK sha=… rollback=none` line in `deploy.log`.

## 4. Verify after deploy

Verification is split into two evidence classes. **Transport evidence** (can the
build machine reach the VM?) and **deployment acceptance evidence** (does the
running systemd process actually execute the binary we transferred, and do
logs arrive?). The mocked harness and a `hostname` smoke test prove only the
former — they never prove the latter.

On the runtime VM (`gcp_iap` shown; swap in plain `ssh` for the other route):

```bash
gcloud compute ssh <instance> --project="$GCP_PROJECT" --zone="$GCP_ZONE" --tunnel-through-iap \
  --command "systemctl status snap-log-forwarder"   # active (running)
journalctl -u snap-log-forwarder -n 20     # delivering, no errors
```

**Deployment acceptance (required at the first authorized rollout):**

```bash
# 1. The RUNNING process executes the transferred binary — compare the
#    kernel's exe link for the live MainPID against the deployed checksum.
MAIN_PID=$(systemctl show -p MainPID --value snap-log-forwarder)
sha256sum /proc/$MAIN_PID/exe     # must equal the deployed sha256
# 2. Logs actually arrive — observe a fresh record in the existing
#    Cloud Logging stream after the deploy timestamp.
gcloud logging read 'resource.type=<resource_type> AND timestamp>="<deploy-timestamp>"' --limit 5
```

Checkpoint offsets should also be advancing (`CHECKPOINT_PATH`), but a
matching `/proc/<MainPID>/exe` checksum plus a fresh log record are the
acceptance criteria.
## 5. Record evidence (closes task 3.1)

Label evidence by class. Transport evidence (harness T14, `hostname` smoke)
is supporting context only; task 3.1 is closed by deployment acceptance
evidence — the `/proc/<MainPID>/exe` checksum match and the fresh Cloud
Logging record.

Append to `openspec/changes/compiler-vm-deploy/tasks.md` under 3.1:

```
*Evidence (YYYY-MM-DD): dry-run + live deploy of <sha>; binary sha256 <sum>;
transport evidence: harness T14 + IAP hostname smoke (routing only);
acceptance evidence: /proc/<MainPID>/exe sha256 = <sum> (matches deployed
binary); Cloud Logging record <insert id/timestamp> observed after deploy;
deploy.log lines: <paste OK line>; rollback path not exercised in prod
(covered by harness T3/T9/T12/T13).*
```

---

## Integration suite (optional, real Linux)

The stubbed harness (`make test-deploy`) is the routine deploy-script check.
The real-Linux integration suite (`deploy/tests/integration.sh`,
`make test-deploy-integration`) is **opt-in**: it is not a prerequisite of
`make test`, `make check`, or routine per-change CI. Run it selectively
after changes to deploy/install/locking behavior and before a deployment
trial or release—not for every code change.

The suite exercises real `flock(2)`, `sudo`, filesystem ownership,
`rename(2)`, and systemd. It creates and removes two throwaway systemd
units (`snap-itest`, `snap-itest-b`) and root-owned install dirs
(`/opt/snap-itest`, `/opt/snap-itest-b`), and includes process-kill tests.
Do not run it on the compiler/staging VM or a production VM — only on the
dedicated test VM described below.

Use a **dedicated, persistent test VM** — a minimal Debian 13 instance with
**2 vCPUs and 512 MiB RAM**, no desktop, with a test-only unprivileged
deploy user and passwordless sudo enabled only inside that VM. It is
**re-used across runs, not thrown out**: the suite's cleanup trap resets
its own state (units, install dirs, lock dir) after every run, so the same
VM is safe for the next one. Keep a clean base image or snapshot in case a
rebuild is ever wanted, and retain run logs. Give it no production
credentials or data; never re-point it at staging or production.

A proven local option is **Lima on Apple Silicon**
(`limactl start --name=snap-itest --cpus=2 --memory=1 template://debian`):
real Debian 13 with systemd as PID 1 (Apple Container cannot do that),
~1.6 GB disk, stop/start between runs. First suite execution on such a VM
(2026-12-09, aarch64): **34 passed, 0 failed, 2 skipped** — recorded in
`openspec/changes/compiler-vm-deploy/tasks.md` §3.2.

After the suite defects are fixed, provision/reset the VM and run as the
deploy user:

```bash
RUN_INTEGRATION=1 make test-deploy-integration
```

Coverage includes authorized and denied privileged preparation, same-target
lock contention across different staging roots, independent-target
concurrency, lock release after killing the holder, SIGKILL before/after
atomic replacement, and partial-copy/checksum failure. Staging-root
ownership/symlink/mode rejection and SSH-disconnect → `rollback=unknown`
plus staging retention remain deploy.sh-side behaviors covered by the
stubbed harness and failure playbook.

> **Status: executed once** on Lima/Debian 13 aarch64 (34 passed, 0 failed,
> 2 skipped, 2026-12-09 — see above and `openspec/changes/compiler-vm-deploy/tasks.md` §3.2).
> Run this suite selectively, not as a per-change gate; amd64 evidence is
> still open (task 3.2).
---

## Failure playbook

The install is transactional. If any step after the swap fails, `install.sh`
automatically restores `.prev` and audits `rollback=restored|failed|…`.

- **`deploy FAILED … rollback=none`** — failure before anything on the
  runtime VM changed. Safe; fix cause, redeploy.
- **`rollback=restored`** — bad binary reverted automatically; service is on
  the previous version. Investigate before redeploying.
- **`rollback=failed` or "operator action required"** — automatic recovery
  did not fully succeed. Do NOT redeploy. On the runtime VM:

  ```bash
  systemctl status snap-log-forwarder        # is it running? on what binary?
  sha256sum /opt/snap/snap-log-forwarder*    # live vs .prev
  cp /opt/snap/snap-log-forwarder.prev /opt/snap/snap-log-forwarder   # manual restore if needed
  systemctl restart snap-log-forwarder
  ```

- **`KillSignal … expected SIGINT`** — the unit file on the runtime VM is
  wrong; fix the unit (`systemctl daemon-reload`), then redeploy.
- **Drain timeout** — the service did not reach `inactive` within
  `DRAIN_TIMEOUT_SECS` (default 30). The running service is untouched.
  Investigate why the app hangs on SIGINT (30 s app drain budget).

Audit trail: `deploy.log` in the repo (compiler VM) records every stage,
SHA, checksum, operator, and rollback outcome on both machines' paths.
