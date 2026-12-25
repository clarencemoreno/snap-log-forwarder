# Phase 2 evidence re-run checklist (Cloud Shell)

Run this **in Google Cloud Shell**, in one session, in order. Tasks
2.1–2.5 were run before but their output was not retained, so they
are unchecked. Each step below saves sanitized output to
`evidence/phase2-rerun/` — that saved output is what lets the task
be checked off. Never paste secrets, tokens, or `/etc/snap/env`
values into the saved files or chat.

Deploy SHA for all runs: `be52d9e36f85cfefafef8bfc5d2d527bc29ce7fc`
(PR #29 merge; superseded by `015fc12` only if you re-pin first —
do not mix SHAs in one session).

## 0. Setup

```bash
cd ~/snap-log-forwarder
git fetch origin && git checkout main && git pull --ff-only
export GCP_PROJECT=portfolio-manager-485109
export GCP_ZONE=us-central1-a
export COMPILER_VM_RESERVATION_HELPER=/path/to/titan-infra/scripts/compiler_vm_reservation.py
export SNAP_SSH_USER=<your pre-authorized POSIX username>
export SSH_TRANSPORT=gcp_iap
mkdir -p evidence/phase2-rerun
```

Confirm the VM is stopped and no reservation is held:

```bash
gcloud compute instances describe titan-compiler-vm \
  --project="$GCP_PROJECT" --zone="$GCP_ZONE" --format='value(status)'
python3 "$COMPILER_VM_RESERVATION_HELPER" verify --app snap || echo "no reservation held (expected)"
```

## 1. Task 2.1 — acquire the reservation

Preflight-only and dry-run bypass the wrapper's reservation
acquisition, so acquire manually first and verify ownership before
every mutation:

```bash
python3 "$COMPILER_VM_RESERVATION_HELPER" acquire --app snap --seconds 900 \
  | tee evidence/phase2-rerun/2.1-acquire.txt
python3 "$COMPILER_VM_RESERVATION_HELPER" verify --app snap \
  | tee evidence/phase2-rerun/2.1-verify.txt
```

## 2. Start the VM (manual — preflight/dry-run require RUNNING)

```bash
gcloud compute instances set-scheduling titan-compiler-vm \
  --project="$GCP_PROJECT" --zone="$GCP_ZONE" \
  --clear-termination-time --clear-max-run-duration --quiet
gcloud compute instances start titan-compiler-vm \
  --project="$GCP_PROJECT" --zone="$GCP_ZONE" --quiet
gcloud compute instances describe titan-compiler-vm \
  --project="$GCP_PROJECT" --zone="$GCP_ZONE" --format='value(status)'
# expect: RUNNING
```

## 3. Task 0.3a — post-provisioning baseline (before 2.6)

Capture the current staging state via IAP and record it explicitly
as a **post-provisioning** baseline (0.3 itself was missed — do not
claim a pre-provisioning baseline):

```bash
gcloud compute ssh titan-compiler-vm --project="$GCP_PROJECT" --zone="$GCP_ZONE" \
  --tunnel-through-iap --command '
    systemctl show -p ExecStart -p KillSignal -p TimeoutStopUSec -p EnvironmentFiles snap-log-forwarder-staging
    sudo -n cat /etc/default/snap-log-forwarder-staging | sed -E "s/^(GCL_PROJECT_ID|SOURCE_PATHS)=.*/\1=<redacted>/"
    ls -l /opt/snap-staging /var/lib/snap-log-forwarder-staging 2>/dev/null || true
  ' | tee evidence/phase2-rerun/0.3a-baseline.txt
```

## 4. Task 2.2 — provision

```bash
gcloud compute ssh titan-compiler-vm --project="$GCP_PROJECT" --zone="$GCP_ZONE" \
  --tunnel-through-iap --command '
    cd ~/snap-log-forwarder && GCL_PROJECT_ID=portfolio-manager-485109 ./deploy/provision.sh
  ' | tee evidence/phase2-rerun/2.2-provision.txt
```

Then verify (save output):

```bash
gcloud compute ssh titan-compiler-vm --project="$GCP_PROJECT" --zone="$GCP_ZONE" \
  --tunnel-through-iap --command '
    ls -ld /opt/snap-staging; stat -c "%a %n" /etc/default/snap-log-forwarder-staging
    grep -E "^(SINK_PROVIDER|GCL_LOG_NAME|STARTUP_POLICY)=" /etc/default/snap-log-forwarder-staging
    systemctl is-active snap-log-forwarder-staging || echo "service not started (expected)"
    cat /etc/tmpfiles.d/snap-deploy.conf
  ' | tee evidence/phase2-rerun/2.2-verify.txt
```

## 5. Tasks 2.2a / 2.3 — EnvironmentFile and skeleton values

- **2.2a:** if `provision.sh` refused a pre-existing non-conforming
  EnvironmentFile, stop — back up the existing files with checksums
  and decide explicitly. Never force the provisioner. If no refusal
  occurred, record that in the evidence file.
- **2.3:** confirm the skeleton already sets
  `SINK_PROVIDER=gcp`, `GCL_LOG_NAME=snap-log-forwarder-staging`,
  `STARTUP_POLICY=backfill`. No manual edits unless a value is
  genuinely wrong.

```bash
gcloud compute ssh titan-compiler-vm --project="$GCP_PROJECT" --zone="$GCP_ZONE" \
  --tunnel-through-iap --command '
    grep -E "^(SINK_PROVIDER|GCL_LOG_NAME|STARTUP_POLICY|GCL_PROJECT_ID|CHECKPOINT_PATH|SOURCE_PATHS)=" /etc/default/snap-log-forwarder-staging
  ' | tee evidence/phase2-rerun/2.3-skeleton.txt
```

## 6. Task 2.4 — preflight-only

```bash
make deploy-cloud-shell SHA=be52d9e36f85cfefafef8bfc5d2d527bc29ce7fc \
  ENVIRONMENT=staging PREFLIGHT_ONLY=1 \
  | tee evidence/phase2-rerun/2.4-preflight.txt
```

All checks must pass. This must not start the VM, arm a timer, or
change anything.

## 7. Task 2.5 — dry-run

```bash
make deploy-cloud-shell SHA=be52d9e36f85cfefafef8bfc5d2d527bc29ce7fc \
  ENVIRONMENT=staging DRY_RUN_ONLY=1 \
  | tee evidence/phase2-rerun/2.5-dryrun.txt
```

Confirm: preflight green, tests passed, stopped before transfer,
no binary/service/config change. The dry-run must not start the VM
or arm a timer.

## 8. Cleanup (always, even on failure)

```bash
gcloud compute instances stop titan-compiler-vm \
  --project="$GCP_PROJECT" --zone="$GCP_ZONE" --quiet
# poll until TERMINATED (finish() does not verify this yet — task 2.5d)
gcloud compute instances describe titan-compiler-vm \
  --project="$GCP_PROJECT" --zone="$GCP_ZONE" --format='value(status)'
python3 "$COMPILER_VM_RESERVATION_HELPER" release --app snap \
  | tee evidence/phase2-rerun/cleanup-release.txt
```

If anything failed or the outcome is ambiguous, **retain the
reservation** and report — do not retry blindly.

## 9. Hand back

Commit `evidence/phase2-rerun/` (sanitized) and tell me the commit
SHA. I will check off 0.3a, 2.1, 2.2, 2.2a, 2.3, 2.4, 2.5 with the
artifact paths. Do not run 2.6 (live deploy) until these are
checked off.
