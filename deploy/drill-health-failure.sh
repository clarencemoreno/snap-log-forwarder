#!/usr/bin/env bash
# 2.8 forced health-failure drill (staging only).
#
# Orchestrates, as separate logged steps with per-step exit codes:
#   1. preconditions (clean tree on main, VM TERMINATED, helper present)
#   2. acquire reservation (--app snap, 900s)
#   3. start titan-compiler-vm
#   4. direct deploy.sh with HEALTH_CHECK_CMD='false' — expect non-zero
#      exit and INSTALL_RESULT rollback=restored
#   5. verify forwarding resumed under the same reservation (canary)
#   6. stop VM, confirm TERMINATED, release exact run-id/generation
#   7. evidence summary
#
# Fail-closed: on error after acquiring, the trap stops the VM and
# releases the reservation with the exact identity. The reservation is
# never force-released.
set -uo pipefail

GCP_PROJECT="${GCP_PROJECT:-portfolio-manager-485109}"
GCP_ZONE="${GCP_ZONE:-us-central1-a}"
TARGET_INSTANCE="titan-compiler-vm"
STAGING_AUTO_STOP_SECS="${STAGING_AUTO_STOP_SECS:-900}"
EVIDENCE_DIR="${EVIDENCE_DIR:-evidence/phase2-rerun/2.8-drill-$(date -u +%Y%m%dT%H%M%SZ)}"
mkdir -p "$EVIDENCE_DIR"
LOG_FILE="$EVIDENCE_DIR/2.8-health-failure-drill.log"
DRILL_EXIT=""
INSTALL_RESULT=""
RESERVATION_RUN_ID=""
RESERVATION_GENERATION=""
RESERVATION_HELD=0

mkdir -p "$EVIDENCE_DIR"
log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" | tee -a "$LOG_FILE"; }
die() { log "drill: $*"; exit 2; }

cleanup_on_error() {
  local rc=$?
  if [ "$rc" -ne 0 ] && [ "$RESERVATION_HELD" = 1 ]; then
    log "drill: error (rc=$rc); fail-closed cleanup: stopping VM and releasing reservation"
    python3 "$COMPILER_VM_RESERVATION_HELPER" verify --app snap \
      --run-id "$RESERVATION_RUN_ID" --generation "$RESERVATION_GENERATION" \
      >>"$LOG_FILE" 2>&1 || { log "drill: reservation ownership uncertain; retaining lease"; return; }
    gcloud compute instances stop "$TARGET_INSTANCE" \
      --project="$GCP_PROJECT" --zone="$GCP_ZONE" >>"$LOG_FILE" 2>&1 \
      || { log "drill: VM stop failed; reservation retained"; return; }
    local _waited=0 _status
    while [ "$_waited" -lt 120 ]; do
      _status="$(gcloud compute instances describe "$TARGET_INSTANCE" \
        --project="$GCP_PROJECT" --zone="$GCP_ZONE" --format='value(status)' 2>/dev/null || true)"
      [ "$_status" = "TERMINATED" ] && break
      sleep 5; _waited=$((_waited + 5))
    done
    [ "$_status" = "TERMINATED" ] || { log "drill: VM not TERMINATED after 120s; reservation retained"; return; }
    gcloud compute instances set-scheduling "$TARGET_INSTANCE" \
      --project="$GCP_PROJECT" --zone="$GCP_ZONE" \
      --clear-termination-time --clear-max-run-duration --quiet >>"$LOG_FILE" 2>&1 \
      || { log "drill: scheduling clear failed; reservation retained"; return; }
    python3 "$COMPILER_VM_RESERVATION_HELPER" release --app snap \
      --run-id "$RESERVATION_RUN_ID" --generation "$RESERVATION_GENERATION" \
      >>"$LOG_FILE" 2>&1 || log "drill: cleanup release failed; reservation retained for manual exact-identity release"
  fi
}
trap cleanup_on_error EXIT

# --- Step 1: preconditions -------------------------------------------------
log "[1/7] Preconditions"
[ "$GCP_PROJECT/$GCP_ZONE/$TARGET_INSTANCE" = "portfolio-manager-485109/us-central1-a/titan-compiler-vm" ] \
  || die "drill only supports the canonical shared compiler VM"
[ -n "${SNAP_SSH_KEY_FILE:-}" ] && [ -r "$SNAP_SSH_KEY_FILE" ] \
  || die "SNAP_SSH_KEY_FILE must point at a readable pre-authorized key"
[ -n "${SNAP_SSH_USER:-}" ] || die "SNAP_SSH_USER is required by the inner deploy"
git diff --quiet && git diff --cached --quiet \
  || die "working tree is not clean"
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] \
  || die "HEAD is not origin/main; pull first"
if [ -z "${COMPILER_VM_RESERVATION_HELPER:-}" ]; then
  for _candidate in \
    "$HOME/titan-infra/scripts/compiler_vm_reservation.py" \
    "$HOME/code/titan-infra/scripts/compiler_vm_reservation.py" \
    "$HOME/projects/titan-infra/scripts/compiler_vm_reservation.py"; do
    [ -f "$_candidate" ] && { COMPILER_VM_RESERVATION_HELPER="$_candidate"; break; }
  done
fi
[ -n "${COMPILER_VM_RESERVATION_HELPER:-}" ] && [ -f "$COMPILER_VM_RESERVATION_HELPER" ] \
  || die "COMPILER_VM_RESERVATION_HELPER not found; clone Titan-Infra first"
VM_STATUS="$(gcloud compute instances describe "$TARGET_INSTANCE" \
  --project="$GCP_PROJECT" --zone="$GCP_ZONE" --format='value(status)')" \
  || die "cannot inspect staging VM"
[ "$VM_STATUS" = "TERMINATED" ] || die "staging VM is $VM_STATUS, expected TERMINATED"
log "[OK] preconditions: clean main, VM TERMINATED, helper=$COMPILER_VM_RESERVATION_HELPER"

# --- Step 2: acquire reservation -------------------------------------------
log "[2/7] Acquiring reservation (--app snap)"
IDENTITY="$(python3 "$COMPILER_VM_RESERVATION_HELPER" acquire --app snap \
  --seconds "$STAGING_AUTO_STOP_SECS")" \
  || die "reservation unavailable; no lifecycle mutation attempted"
read -r RESERVATION_RUN_ID RESERVATION_GENERATION <<<"$IDENTITY"
[[ "$RESERVATION_RUN_ID" =~ ^[0-9a-f]{32}$ && "$RESERVATION_GENERATION" =~ ^[1-9][0-9]*$ ]] \
  || die "invalid reservation identity: $IDENTITY"
RESERVATION_HELD=1
log "[OK] reservation run_id=$RESERVATION_RUN_ID generation=$RESERVATION_GENERATION"

# --- Step 3: start VM -------------------------------------------------------
log "[3/7] Starting staging VM"
remote_assert() { # remote_assert <command> — IAP tunnel + plain ssh, never
  # gcloud compute ssh (which publishes SSH keys). Mirrors deploy.sh.
  local key_file port tries rc
  key_file="$SNAP_SSH_KEY_FILE"
  [ -r "$key_file" ] || die "SNAP_SSH_KEY_FILE must point at a readable pre-authorized key"
  port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')" \
    || die "could not allocate a local port for the IAP tunnel"
  gcloud compute start-iap-tunnel "$TARGET_INSTANCE" 22 \
    --project="$GCP_PROJECT" --zone="$GCP_ZONE" \
    --local-host-port="127.0.0.1:$port" >>"$LOG_FILE" 2>&1 &
  local tunnel_pid=$!
  tries=0
  while [ "$tries" -lt 40 ]; do
    if python3 -c "import socket, sys; s = socket.socket(); s.settimeout(1); sys.exit(0 if s.connect_ex(('127.0.0.1', $port)) == 0 else 1)" 2>/dev/null; then break; fi
    tries=$((tries + 1)); sleep 0.25
  done
  if [ "$tries" -ge 40 ]; then
    kill "$tunnel_pid" 2>/dev/null || true; wait "$tunnel_pid" 2>/dev/null || true
    die "IAP tunnel to $TARGET_INSTANCE did not become ready"
  fi
  ssh -i "$key_file" -o IdentitiesOnly=yes -o BatchMode=yes \
    -o StrictHostKeyChecking=accept-new \
    -o HostKeyAlias="$GCP_PROJECT-$GCP_ZONE-$TARGET_INSTANCE" \
    -p "$port" "$SNAP_SSH_USER@127.0.0.1" "$1" 2>>"$LOG_FILE"
  rc=$?
  kill "$tunnel_pid" 2>/dev/null || true; wait "$tunnel_pid" 2>/dev/null || true
  return "$rc"
}
python3 "$COMPILER_VM_RESERVATION_HELPER" verify --app snap \
  --run-id "$RESERVATION_RUN_ID" --generation "$RESERVATION_GENERATION" \
  >>"$LOG_FILE" 2>&1 || die "reservation ownership lost before VM start"
gcloud compute instances start "$TARGET_INSTANCE" \
  --project="$GCP_PROJECT" --zone="$GCP_ZONE" >>"$LOG_FILE" 2>&1 \
  || die "VM start failed"
log "[OK] VM started"
remote_assert 'sudo -n true' || die "IAP user $SNAP_SSH_USER cannot run sudo -n commands"
remote_assert 'sudo -n sha256sum /opt/snap-staging/snap-log-forwarder >/dev/null' \
  || die "IAP user cannot run the sudo -n commands the drill needs"
log "[OK] IAP user sudo -n verified"
remote_assert 'systemctl is-active --quiet snap-log-forwarder-staging' \
  || die "staging service not active before drill"
PRE_EXE="$(remote_assert 'readlink /proc/$(systemctl show -p MainPID --value snap-log-forwarder-staging)/exe')" \
  || die "cannot capture pre-drill /proc/<MainPID>/exe"
log "pre-drill service exe=$PRE_EXE"

# --- Step 4: forced health-failure drill -----------------------------------
log "[4/7] Direct deploy.sh with HEALTH_CHECK_CMD='false' (expect non-zero + rollback=restored)"
python3 "$COMPILER_VM_RESERVATION_HELPER" verify --app snap \
  --run-id "$RESERVATION_RUN_ID" --generation "$RESERVATION_GENERATION" \
  >>"$LOG_FILE" 2>&1 || die "reservation ownership lost before drill deploy"
SHA="$(git rev-parse HEAD)"
PRE_SHA="$(remote_assert "sudo -n sha256sum /opt/snap-staging/snap-log-forwarder | awk '{print \$1}'")" \
  || die "cannot capture pre-drill live binary checksum"
[ -n "$PRE_SHA" ] || die "pre-drill live binary checksum is empty"
log "pre-drill live sha256=$PRE_SHA"
DRILL_LOG="$EVIDENCE_DIR/2.8-drill-deploy-$(date -u +%Y%m%dT%H%M%SZ).log"
set +e
SSH_TRANSPORT=gcp_iap GCP_PROJECT="$GCP_PROJECT" GCP_ZONE="$GCP_ZONE" \
  TRADER_HOST="$TARGET_INSTANCE" SERVICE_NAME=snap-log-forwarder-staging \
  INSTALL_DIR=/opt/snap-staging BINARY_NAME=snap-log-forwarder \
  REMOTE_SUDO='sudo -n' \
  HEALTH_CHECK_CMD='false' HEALTH_CHECK_SECS=5 \
  ./deploy/deploy.sh "$SHA" >"$DRILL_LOG" 2>&1
DRILL_EXIT=$?
set -e
cat "$DRILL_LOG" >>"$LOG_FILE"
INSTALL_RESULT="$(grep -E '^INSTALL_RESULT rollback=(restored|failed|first_install_stopped|none)$' "$DRILL_LOG" | tail -n 1 || true)"
log "DRILL_EXIT=$DRILL_EXIT INSTALL_RESULT=$INSTALL_RESULT (full deploy output: $DRILL_LOG)"
if [ "$DRILL_EXIT" -ne 0 ] && [ "$INSTALL_RESULT" != "INSTALL_RESULT rollback=restored" ]; then
  log "drill: deploy.sh output (last 40 lines):"
  tail -n 40 "$DRILL_LOG" | tee -a "$LOG_FILE"
fi
[ "$DRILL_EXIT" -ne 0 ] || die "drill unexpectedly succeeded; health failure was not injected"
[ "$INSTALL_RESULT" = "INSTALL_RESULT rollback=restored" ] \
  || die "expected rollback=restored, got: ${INSTALL_RESULT:-<none>}"
grep -q "install: health check failed for sha=$SHA" "$DRILL_LOG" \
  || die "no explicit health-check failure evidence in deploy output"
POST_SHA="$(remote_assert "sudo -n sha256sum /opt/snap-staging/snap-log-forwarder | awk '{print \$1}'")" \
  || die "cannot capture post-drill live binary checksum"
[ "$POST_SHA" = "$PRE_SHA" ] || die "live binary checksum not restored: pre=$PRE_SHA post=$POST_SHA"
remote_assert "systemctl is-active --quiet snap-log-forwarder-staging" \
  || die "service not active after rollback"
POST_EXE="$(remote_assert 'readlink /proc/$(systemctl show -p MainPID --value snap-log-forwarder-staging)/exe')" \
  || die "cannot capture post-drill /proc/<MainPID>/exe"
[ "$POST_EXE" = "$PRE_EXE" ] || die "service exe not restored: pre=$PRE_EXE post=$POST_EXE"
log "[OK] forced health failure rolled back: checksum restored ($POST_SHA), exe restored ($POST_EXE), service active"

# --- Step 5: verify forwarding resumed under the same reservation -----------
# No second interactive deploy: the rolled-back service must forward a
# fresh canary line, proving the rollback left a working forwarder.
log "[5/7] Verifying forwarding resumed (canary under same reservation)"
python3 "$COMPILER_VM_RESERVATION_HELPER" verify --app snap \
  --run-id "$RESERVATION_RUN_ID" --generation "$RESERVATION_GENERATION" \
  >>"$LOG_FILE" 2>&1 || die "reservation ownership lost before canary"
CANARY_ID="snap-drill-canary-$(date -u +%s)"
# Append as the service user to the configured regular source, then
# require the exact Cloud Logging record and the checkpoint to reach
# the canary's end byte.
remote_assert "set -eu
SOURCE_PATH=\$(sudo -n awk -F= '\$1 == \"SOURCE_PATHS\" { print substr(\$0, index(\$0, \"=\") + 1) }' /etc/snap/env | awk -F, '{print \$1}')
[ -n \"\$SOURCE_PATH\" ] || exit 32
[ -f \"\$SOURCE_PATH\" ] || exit 33
SVC_USER=\$(systemctl show -p User --value snap-log-forwarder-staging)
printf '%s\n' '{\"canary_id\":\"$CANARY_ID\",\"level\":\"INFO\",\"msg\":\"drill canary\"}' | sudo -n -u \"\$SVC_USER\" tee -a \"\$SOURCE_PATH\" >/dev/null
stat -c '%s' \"\$SOURCE_PATH\"" >"$EVIDENCE_DIR/canary-end-byte" \
  || die "cannot append drill canary as service user"
END_BYTE="$(cat "$EVIDENCE_DIR/canary-end-byte")"
log "canary $CANARY_ID appended; end byte=$END_BYTE"
LOG_SEEN=0; WAITED=0
while [ "$WAITED" -lt 120 ]; do
  if gcloud logging read \
    "logName=projects/$GCP_PROJECT/logs/snap-log-forwarder-staging AND jsonPayload.canary_id=\"$CANARY_ID\"" \
    --project="$GCP_PROJECT" --freshness=10m --limit=1 \
    --format='value(timestamp)' 2>/dev/null | grep -q .; then LOG_SEEN=1; break; fi
  sleep 5; WAITED=$((WAITED + 5))
done
[ "$LOG_SEEN" = 1 ] || die "no exact Cloud Logging record for canary $CANARY_ID within 120s"
CKPT_OK=0; WAITED=0
while [ "$WAITED" -lt 120 ]; do
  _ckpt="$(remote_assert "sudo -n awk -F= '\$1 == \"CHECKPOINT_PATH\" { print substr(\$0, index(\$0, \"=\") + 1) }' /etc/snap/env | xargs -I{} python3 -c 'import json,sys; d=json.load(open(sys.argv[1]))[\"sources\"]; print(max(v[\"offset\"] for k,v in d.items() if \"app.jsonl\" in k))' {}" 2>/dev/null || true)"
  [ -n "$_ckpt" ] && [ "$_ckpt" -ge "$END_BYTE" ] && { CKPT_OK=1; break; }
  sleep 5; WAITED=$((WAITED + 5))
done
[ "$CKPT_OK" = 1 ] || die "checkpoint did not reach canary end byte $END_BYTE (last=$_ckpt)"
log "[OK] forwarding resumed: Cloud Logging record + checkpoint >= $END_BYTE for canary $CANARY_ID"

# --- Step 6: stop, confirm TERMINATED, release ------------------------------
log "[6/7] Stopping VM and releasing reservation"
python3 "$COMPILER_VM_RESERVATION_HELPER" verify --app snap \
  --run-id "$RESERVATION_RUN_ID" --generation "$RESERVATION_GENERATION" \
  >>"$LOG_FILE" 2>&1 || die "reservation ownership lost before stop; not stopping"
gcloud compute instances stop "$TARGET_INSTANCE" \
  --project="$GCP_PROJECT" --zone="$GCP_ZONE" >>"$LOG_FILE" 2>&1 \
  || die "VM stop failed"
for _ in $(seq 1 24); do
  [ "$(gcloud compute instances describe "$TARGET_INSTANCE" \
    --project="$GCP_PROJECT" --zone="$GCP_ZONE" --format='value(status)' 2>/dev/null)" = "TERMINATED" ] \
    && break
  sleep 5
done
[ "$(gcloud compute instances describe "$TARGET_INSTANCE" \
  --project="$GCP_PROJECT" --zone="$GCP_ZONE" --format='value(status)')" = "TERMINATED" ] \
  || die "VM did not reach TERMINATED; reservation retained"
gcloud compute instances set-scheduling "$TARGET_INSTANCE" \
  --project="$GCP_PROJECT" --zone="$GCP_ZONE" \
  --clear-termination-time --clear-max-run-duration --quiet >>"$LOG_FILE" 2>&1 \
  || die "failed to clear termination schedule before release"
python3 "$COMPILER_VM_RESERVATION_HELPER" release --app snap \
  --run-id "$RESERVATION_RUN_ID" --generation "$RESERVATION_GENERATION" >>"$LOG_FILE" 2>&1 \
  || die "reservation release failed"
RESERVATION_HELD=0
log "[OK] VM TERMINATED, reservation released"

# --- Step 7: summary ---------------------------------------------------------
log "[7/7] Summary"
log "DRILL_EXIT=$DRILL_EXIT INSTALL_RESULT=$INSTALL_RESULT PRE_SHA=$PRE_SHA POST_SHA=$POST_SHA"
log "evidence: $LOG_FILE (deploy transcript: $DRILL_LOG)"
log "[OK] 2.8 drill complete"
