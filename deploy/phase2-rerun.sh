#!/usr/bin/env bash
# Phase 2 evidence re-run steps (Cloud Shell only).
#
# Each subcommand performs one checklist step and tees sanitized output
# to evidence/phase2-rerun/. Run in order:
#   acquire -> start -> baseline -> provision -> verify -> preflight -> dryrun -> stop
# or run all:  phase2-rerun.sh all
#
# Required env (no defaults — user-specific):
#   COMPILER_VM_RESERVATION_HELPER  reviewed Titan-Infra compiler_vm_reservation.py
# SNAP_SSH_USER defaults to the OS Login username derived from the
# gcloud account email (clydemoreno@gmail.com -> clydemoreno_gmail_com);
# export it only to override. SNAP_SSH_KEY_FILE defaults to
# ~/.ssh/google_compute_engine for the wrapper's preflight/dry-run.
# Defaults (override on the make command line):
#   GCP_PROJECT, GCP_ZONE, STAGING_INSTANCE, GCL_PROJECT_ID, PHASE2_SHA
set -euo pipefail

GCP_PROJECT="${GCP_PROJECT:-portfolio-manager-485109}"
GCP_ZONE="${GCP_ZONE:-us-central1-a}"
STAGING_INSTANCE="${STAGING_INSTANCE:-titan-compiler-vm}"
GCL_PROJECT_ID="${GCL_PROJECT_ID:-portfolio-manager-485109}"
PHASE2_SHA="${PHASE2_SHA:-be52d9e36f85cfefafef8bfc5d2d527bc29ce7fc}"
EVIDENCE_DIR="${EVIDENCE_DIR:-evidence/phase2-rerun}"

die() { echo "phase2-rerun: $*" >&2; exit 2; }

require_helper() {
  if [ -z "${COMPILER_VM_RESERVATION_HELPER:-}" ]; then
    # Auto-detect in common Titan-Infra checkout locations.
    local candidate
    for candidate in \
      "$HOME/titan-infra/scripts/compiler_vm_reservation.py" \
      "$HOME/code/projects/titan-infra/scripts/compiler_vm_reservation.py" \
      "$HOME/code/titan-infra/scripts/compiler_vm_reservation.py" \
      "$HOME/Titan-Infra/scripts/compiler_vm_reservation.py"; do
      [ -f "$candidate" ] && { COMPILER_VM_RESERVATION_HELPER="$candidate"; break; }
    done
    [ -n "${COMPILER_VM_RESERVATION_HELPER:-}" ] || \
      COMPILER_VM_RESERVATION_HELPER="$(find "$HOME" -maxdepth 4 -name compiler_vm_reservation.py -path '*titan-infra*' 2>/dev/null | head -1 || true)"
  fi
  [ -n "${COMPILER_VM_RESERVATION_HELPER:-}" ] && [ -f "$COMPILER_VM_RESERVATION_HELPER" ] \
    || die "COMPILER_VM_RESERVATION_HELPER must point at the reviewed Titan-Infra compiler_vm_reservation.py (clone Titan-Infra first)"
}

require_ssh_user() {
  if [ -z "${SNAP_SSH_USER:-}" ]; then
    # Derive the VM OS Login username from the gcloud account email
    # (clydemoreno@gmail.com -> clydemoreno_gmail_com). This is only a
    # default for the wrapper's preflight/dry-run; export SNAP_SSH_USER
    # to override. `gcloud compute ssh` itself does not need it.
    local account
    account="$(gcloud auth list --filter=status:ACTIVE --format='value(account)' 2>/dev/null || true)"
    if [ -z "$account" ] || [ "$account" = "(unset)" ]; then
      account="$(gcloud config get-value account 2>/dev/null || true)"
    fi
    if [ -n "$account" ] && [ "$account" != "(unset)" ]; then
      SNAP_SSH_USER="$(printf '%s' "$account" | tr '@.' '__')"
      export SNAP_SSH_USER
      echo "phase2-rerun: SNAP_SSH_USER unset; derived from account ($SNAP_SSH_USER)"
    fi
  fi
}

# Run a command on the VM via IAP tunnel; output is teed to the evidence file.
remote() {
  local file="$1"; shift
  require_ssh_user
  mkdir -p "$EVIDENCE_DIR"
  gcloud compute ssh "$STAGING_INSTANCE" --project="$GCP_PROJECT" --zone="$GCP_ZONE" \
    --tunnel-through-iap --command "$*" 2>&1 | tee "$EVIDENCE_DIR/$file"
}

cmd_acquire() {
  require_helper
  mkdir -p "$EVIDENCE_DIR"
  local identity run_id generation
  identity="$(python3 "$COMPILER_VM_RESERVATION_HELPER" acquire --app snap --seconds 900)"
  printf '%s\n' "$identity" | tee "$EVIDENCE_DIR/2.1-acquire.txt" > /dev/null
  printf '%s\n' "$identity" > "$EVIDENCE_DIR/.reservation-identity"
  read -r run_id generation <<<"$identity"
  [[ "$run_id" =~ ^[0-9a-f]{32}$ && "$generation" =~ ^[1-9][0-9]*$ ]] \
    || die "invalid compiler VM reservation identity: $identity"
  python3 "$COMPILER_VM_RESERVATION_HELPER" verify --app snap \
    --run-id "$run_id" --generation "$generation" \
    | tee "$EVIDENCE_DIR/2.1-verify.txt"
}

cmd_start() {
  gcloud compute instances set-scheduling "$STAGING_INSTANCE" \
    --project="$GCP_PROJECT" --zone="$GCP_ZONE" \
    --clear-termination-time --clear-max-run-duration --quiet
  gcloud compute instances start "$STAGING_INSTANCE" \
    --project="$GCP_PROJECT" --zone="$GCP_ZONE" --quiet
  gcloud compute instances describe "$STAGING_INSTANCE" \
    --project="$GCP_PROJECT" --zone="$GCP_ZONE" --format='value(status)' \
    | tee "$EVIDENCE_DIR/start-status.txt"
  # sshd is not listening immediately after start; wait for IAP SSH
  # before the next step (baseline) tries to connect.
  local waited=0
  while [ "$waited" -lt 120 ]; do
    if gcloud compute ssh "$STAGING_INSTANCE" --project="$GCP_PROJECT" --zone="$GCP_ZONE" \
         --tunnel-through-iap --command 'true' >/dev/null 2>&1; then
      echo "phase2-rerun: IAP SSH ready after ${waited}s" | tee -a "$EVIDENCE_DIR/start-status.txt"
      return 0
    fi
    sleep 5; waited=$((waited + 5))
  done
  die "IAP SSH to $STAGING_INSTANCE did not become ready within 120s"
}

cmd_baseline() {
  remote 0.3a-baseline.txt '
    systemctl show -p ExecStart -p KillSignal -p TimeoutStopUSec -p EnvironmentFiles snap-log-forwarder-staging
    sudo -n sed -E "s/^(GCL_PROJECT_ID|SOURCE_PATHS)=.*/\1=<redacted>/" /etc/default/snap-log-forwarder-staging
    ls -l /opt/snap-staging /var/lib/snap-log-forwarder-staging 2>/dev/null || true
  '
}

cmd_provision() {
  # The VM has no checkout yet (home is /home/<os-login-user>); clone
  # once, then pull, then provision from the VM's own checkout.
  remote 2.2-provision.txt \
    "cd ~ && { [ -d snap-log-forwarder ] || git clone https://github.com/clarencemoreno/snap-log-forwarder.git; } && cd snap-log-forwarder && git pull --ff-only && GCL_PROJECT_ID=$GCL_PROJECT_ID bash ./deploy/provision.sh"
}

cmd_verify() {
  remote 2.2-verify.txt '
    ls -ld /opt/snap-staging; stat -c "%a %n" /etc/default/snap-log-forwarder-staging
    sudo -n grep -E "^(SINK_PROVIDER|GCL_LOG_NAME|STARTUP_POLICY)=" /etc/default/snap-log-forwarder-staging
    systemctl is-active snap-log-forwarder-staging || echo "service not started (expected)"
    sudo -n cat /etc/tmpfiles.d/snap-deploy.conf
  '
  remote 2.3-skeleton.txt '
    sudo -n grep -E "^(SINK_PROVIDER|GCL_LOG_NAME|STARTUP_POLICY|GCL_PROJECT_ID|CHECKPOINT_PATH|SOURCE_PATHS)=" /etc/default/snap-log-forwarder-staging
  '
}

# The wrapper's remote_run uses raw ssh with an explicit key and user
# (not `gcloud compute ssh`). Default the key to the one gcloud just
# used successfully and derive the user from the account email.
wrapper_ssh_env() {
  require_ssh_user
  [ -n "${SNAP_SSH_USER:-}" ] || die "SNAP_SSH_USER is required for the wrapper's IAP transport"
  # Explicit export wins; otherwise prefer the Cloud Shell key, then
  # id_ed25519 (mirrors cloud-shell-deploy.sh / drill-health-failure.sh).
  if [ -n "${SNAP_SSH_KEY_FILE:-}" ]; then
    [ -r "$SNAP_SSH_KEY_FILE" ] || die "SNAP_SSH_KEY_FILE not readable: $SNAP_SSH_KEY_FILE"
  else
    for _key in "$HOME/.ssh/google_compute_engine" "$HOME/.ssh/id_ed25519"; do
      if [ -r "$_key" ]; then SNAP_SSH_KEY_FILE="$_key"; break; fi
    done
    [ -n "${SNAP_SSH_KEY_FILE:-}" ] || die "no readable pre-authorized SSH key; checked \$HOME/.ssh/google_compute_engine and \$HOME/.ssh/id_ed25519 (set SNAP_SSH_KEY_FILE)"
  fi
  export SNAP_SSH_KEY_FILE
  unset _key
  echo "phase2-rerun: wrapper SSH user=$SNAP_SSH_USER key=$SNAP_SSH_KEY_FILE"
}

cmd_preflight() {
  wrapper_ssh_env
  mkdir -p "$EVIDENCE_DIR"
  make deploy-cloud-shell SHA="$PHASE2_SHA" ENVIRONMENT=staging PREFLIGHT_ONLY=1 \
    2>&1 | tee "$EVIDENCE_DIR/2.4-preflight.txt"
}

cmd_dryrun() {
  wrapper_ssh_env
  mkdir -p "$EVIDENCE_DIR"
  make deploy-cloud-shell SHA="$PHASE2_SHA" ENVIRONMENT=staging DRY_RUN_ONLY=1 \
    2>&1 | tee "$EVIDENCE_DIR/2.5-dryrun.txt"
}

cmd_stop() {
  gcloud compute instances stop "$STAGING_INSTANCE" \
    --project="$GCP_PROJECT" --zone="$GCP_ZONE" --quiet
  # finish() does not verify TERMINATED yet (task 2.5d); poll here.
  local waited=0 status
  while [ "$waited" -lt 120 ]; do
    status="$(gcloud compute instances describe "$STAGING_INSTANCE" \
      --project="$GCP_PROJECT" --zone="$GCP_ZONE" --format='value(status)' 2>/dev/null || true)"
    [ "$status" = TERMINATED ] && break
    sleep 5; waited=$((waited + 5))
  done
  echo "$status" | tee "$EVIDENCE_DIR/stop-status.txt"
  [ "$status" = TERMINATED ] || die "VM did not reach TERMINATED; reservation retained"
  require_helper
  local run_id generation
  [ -f "$EVIDENCE_DIR/.reservation-identity" ] \
    || die "no saved reservation identity; run phase2-acquire first"
  read -r run_id generation < "$EVIDENCE_DIR/.reservation-identity"
  python3 "$COMPILER_VM_RESERVATION_HELPER" release --app snap \
    --run-id "$run_id" --generation "$generation" \
    | tee "$EVIDENCE_DIR/cleanup-release.txt"
  rm -f "$EVIDENCE_DIR/.reservation-identity"
}

# 2.9 cold-stop/start acceptance: reserve -> start -> lock -> preflight
# -> stop (stop verifies TERMINATED and releases the reservation).
# No provision/baseline/dry-run: the VM is already provisioned, and the
# point is that a cold start recreates /run/lock/snap-deploy via
# tmpfiles and strict preflight still passes. PHASE2_SHA defaults to
# origin/main when unset (preflight only; no deploy).
cmd_lock() {
  remote 2.9-lock.txt '
    [ -d /run/lock/snap-deploy ] || { echo "FAIL: /run/lock/snap-deploy missing after cold start"; exit 1; }
    stat -c "%a %U:%G %n" /run/lock/snap-deploy
    sudo -n cat /etc/tmpfiles.d/snap-deploy.conf
  '
}

cmd_cold_start() {
  if [ -z "${PHASE2_SHA:-}" ]; then
    PHASE2_SHA="$(git rev-parse origin/main 2>/dev/null || true)"
    [ -n "$PHASE2_SHA" ] || die "PHASE2_SHA unset and origin/main unavailable; fetch origin first"
    export PHASE2_SHA
  fi
  cmd_acquire; cmd_start; cmd_lock; cmd_preflight; cmd_stop
}

case "${1:-}" in
  cold-start) cmd_cold_start ;;
  acquire)   cmd_acquire ;;
  start)     cmd_start ;;
  baseline)  cmd_baseline ;;
  provision) cmd_provision ;;
  verify)    cmd_verify ;;
  preflight) cmd_preflight ;;
  dryrun)    cmd_dryrun ;;
  stop)      cmd_stop ;;
  all)
    cmd_acquire; cmd_start; cmd_baseline; cmd_provision; cmd_verify
    cmd_preflight; cmd_dryrun; cmd_stop ;;
  *) die "usage: $0 {acquire|start|baseline|provision|verify|preflight|dryrun|stop|all|cold-start}" ;;
esac
