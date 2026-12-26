#!/usr/bin/env bash
# 2.8 forced health-failure drill (staging only).
#
#   1. preconditions (clean tree on main, VM TERMINATED, helper present)
#   2. acquire reservation (--app snap, 900s)
#   3. start titan-compiler-vm; resolve staging config from the unit
#   4. direct deploy.sh with HEALTH_CHECK_CMD='false' — expect non-zero
#      exit, exact health-failure line, INSTALL_RESULT rollback=restored,
#      and the running process digest restored
#   5. canary as the service UID to the configured source; require the
#      exact Cloud Logging record and checkpoint offset >= end byte
#   6. stop, confirm TERMINATED, clear scheduling, release exact identity
#   7. evidence summary
#
# Fail-closed: one cleanup path re-verifies the lease before every
# lifecycle/scheduling mutation; the lease is retained if any check
# or mutation is uncertain. Evidence is a private mktemp directory.
set -uo pipefail

GCP_PROJECT="${GCP_PROJECT:-portfolio-manager-485109}"
GCP_ZONE="${GCP_ZONE:-us-central1-a}"
TARGET_INSTANCE="titan-compiler-vm"
STAGING_AUTO_STOP_SECS="${STAGING_AUTO_STOP_SECS:-900}"
EXPECTED_ENV_FILE="${EXPECTED_ENV_FILE:-/etc/snap-staging/env}"
EXPECTED_GCL_PROJECT="${EXPECTED_GCL_PROJECT:-titan-project-10122026}"
EXPECTED_GCL_LOG="${EXPECTED_GCL_LOG:-snap-log-forwarder-staging}"
SERVICE_NAME="snap-log-forwarder-staging"
INSTALL_DIR="/opt/snap-staging"
BINARY_NAME="snap-log-forwarder"

umask 077
EVIDENCE_BASE="${EVIDENCE_BASE:-evidence/phase2-rerun}"
mkdir -p "$EVIDENCE_BASE" || { echo "drill: cannot create evidence base $EVIDENCE_BASE" >&2; exit 2; }
EVIDENCE_DIR="$(mktemp -d "$EVIDENCE_BASE/2.8-drill.XXXXXX")" \
  || { echo "drill: cannot create private evidence directory under $EVIDENCE_BASE" >&2; exit 2; }
LOG_FILE="$EVIDENCE_DIR/drill.log"
DRILL_LOG="$EVIDENCE_DIR/deploy.log"
DRILL_EXIT=""
INSTALL_RESULT=""
RESERVATION_RUN_ID=""
RESERVATION_GENERATION=""
RESERVATION_HELD=0
VM_STARTED=0

log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" | tee -a "$LOG_FILE"; }
die() { log "drill: $*"; exit 2; }

verify_lease() { # verify_lease <context>
  python3 "$COMPILER_VM_RESERVATION_HELPER" verify --app snap \
    --run-id "$RESERVATION_RUN_ID" --generation "$RESERVATION_GENERATION" \
    >>"$LOG_FILE" 2>&1 || die "reservation ownership lost $1"
}

# One fail-closed cleanup path, used by the trap and by step 6.
cleanup_vm_and_release() { # cleanup_vm_and_release <context>
  local ctx="$1"
  verify_lease "before $ctx stop"
  gcloud compute instances stop "$TARGET_INSTANCE" \
    --project="$GCP_PROJECT" --zone="$GCP_ZONE" >>"$LOG_FILE" 2>&1 \
    || { log "drill: VM stop failed ($ctx); reservation retained"; return 1; }
  local waited=0 status
  while [ "$waited" -lt 120 ]; do
    status="$(gcloud compute instances describe "$TARGET_INSTANCE" \
      --project="$GCP_PROJECT" --zone="$GCP_ZONE" --format='value(status)' 2>/dev/null || true)"
    [ "$status" = "TERMINATED" ] && break
    sleep 5; waited=$((waited + 5))
  done
  [ "$status" = "TERMINATED" ] || { log "drill: VM not TERMINATED after 120s ($ctx); reservation retained"; return 1; }
  verify_lease "before $ctx scheduling clear"
  gcloud compute instances set-scheduling "$TARGET_INSTANCE" \
    --project="$GCP_PROJECT" --zone="$GCP_ZONE" \
    --clear-termination-time --clear-max-run-duration --quiet >>"$LOG_FILE" 2>&1 \
    || { log "drill: scheduling clear failed ($ctx); reservation retained"; return 1; }
  local sched
  sched="$(gcloud compute instances describe "$TARGET_INSTANCE" \
    --project="$GCP_PROJECT" --zone="$GCP_ZONE" \
    --format='value(scheduling.terminationTime,scheduling.maxRunDuration)' 2>/dev/null || true)"
  [ -z "$sched" ] || { log "drill: termination schedule still present ($sched); reservation retained"; return 1; }
  verify_lease "before $ctx release"
  python3 "$COMPILER_VM_RESERVATION_HELPER" release --app snap \
    --run-id "$RESERVATION_RUN_ID" --generation "$RESERVATION_GENERATION" \
    >>"$LOG_FILE" 2>&1 || { log "drill: release failed ($ctx); reservation retained"; return 1; }
  RESERVATION_HELD=0
  log "[OK] VM TERMINATED, scheduling cleared, reservation released ($ctx)"
  return 0
}

cleanup_on_error() {
  local rc=$?
  if [ "$rc" -ne 0 ] && [ "$RESERVATION_HELD" = 1 ] && [ "$VM_STARTED" = 1 ]; then
    log "drill: error (rc=$rc); fail-closed cleanup"
    cleanup_vm_and_release "error-trap" || true
  fi
}
trap cleanup_on_error EXIT

# IAP tunnel + plain ssh with the pre-authorized key. Never
# `gcloud compute ssh` (it publishes SSH keys). Mirrors deploy.sh.
remote_assert() {
  local key_file port tries rc tunnel_pid
  key_file="$SNAP_SSH_KEY_FILE"
  [ -r "$key_file" ] || die "SNAP_SSH_KEY_FILE must point at a readable pre-authorized key"
  port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')" \
    || die "could not allocate a local port for the IAP tunnel"
  gcloud compute start-iap-tunnel "$TARGET_INSTANCE" 22 \
    --project="$GCP_PROJECT" --zone="$GCP_ZONE" \
    --local-host-port="127.0.0.1:$port" >>"$LOG_FILE" 2>&1 &
  tunnel_pid=$!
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
  --project="$GCP_PROJECT" --zone="$GCP_ZONE" --format='value(status)' 2>/dev/null || true)"
[ "$VM_STATUS" = "TERMINATED" ] || die "staging VM is $VM_STATUS, expected TERMINATED"
log "[OK] preconditions: clean main, VM TERMINATED, helper=$COMPILER_VM_RESERVATION_HELPER"

# --- Step 2: acquire reservation -------------------------------------------
log "[2/7] Acquiring reservation (--app snap)"
IDENTITY="$(python3 "$COMPILER_VM_RESERVATION_HELPER" acquire --app snap \
  --seconds "$STAGING_AUTO_STOP_SECS" 2>>"$LOG_FILE")" || die "reservation unavailable; no lifecycle mutation attempted"
read -r RESERVATION_RUN_ID RESERVATION_GENERATION <<<"$IDENTITY"
[[ "$RESERVATION_RUN_ID" =~ ^[0-9a-f]{32}$ && "$RESERVATION_GENERATION" =~ ^[1-9][0-9]*$ ]] \
  || die "invalid reservation identity: $IDENTITY"
RESERVATION_HELD=1
log "[OK] reservation run_id=$RESERVATION_RUN_ID generation=$RESERVATION_GENERATION"

# --- Step 3: start VM, resolve staging config ------------------------------
log "[3/7] Starting staging VM"
verify_lease "before VM start"
gcloud compute instances start "$TARGET_INSTANCE" \
  --project="$GCP_PROJECT" --zone="$GCP_ZONE" >>"$LOG_FILE" 2>&1 || die "VM start failed"
VM_STARTED=1
log "[OK] VM started"

# Command-specific sudo: require each privileged command the drill uses.
remote_assert "sudo -n -l" >"$EVIDENCE_DIR/sudo-list" \
  || die "cannot query sudo -n -l for $SNAP_SSH_USER"
for _cmd in "sha256sum /proc" "systemctl show" "awk" "python3" "tee -a" "sudo -n -u"; do
  grep -q "$_cmd" "$EVIDENCE_DIR/sudo-list" \
    || die "sudo -n -l does not allow required command: $_cmd"
done
log "[OK] command-specific sudo -n verified"

# Resolve config from the unit, never from a hardcoded env path.
remote_assert "systemctl show -p EnvironmentFiles -p User --value $SERVICE_NAME" \
  >"$EVIDENCE_DIR/unit" || die "cannot query unit EnvironmentFiles/User"
ENV_FILE="$(awk -F= '/^EnvironmentFiles=/{print $2; exit}' "$EVIDENCE_DIR/unit" | awk '{print $1}')"
SVC_USER="$(awk -F= '/^User=/{print $2; exit}' "$EVIDENCE_DIR/unit")"
[ "$ENV_FILE" = "$EXPECTED_ENV_FILE" ] || die "unit EnvironmentFile is $ENV_FILE, expected $EXPECTED_ENV_FILE"
[ -n "$SVC_USER" ] || die "unit User is empty"
log "[OK] unit EnvironmentFile=$ENV_FILE User=$SVC_USER"

# Read the env file once with privilege; parse as data, reject
# missing/duplicate/ambiguous keys.
remote_assert "sudo -n cat $ENV_FILE" >"$EVIDENCE_DIR/env" \
  || die "cannot read $ENV_FILE with sudo -n"
python3 - "$EVIDENCE_DIR/env" <<'PY' >"$EVIDENCE_DIR/config" \
  || die "staging env file is missing/duplicate/ambiguous"
import sys
seen = {}
for line in open(sys.argv[1]):
    line = line.strip()
    if not line or line.startswith("#") or "=" not in line:
        continue
    k, v = line.split("=", 1)
    if k in seen:
        sys.exit(f"duplicate env key: {k}")
    seen[k] = v
for k in ("SOURCE_PATHS", "CHECKPOINT_PATH", "GCL_PROJECT_ID", "GCL_LOG_NAME"):
    if k not in seen:
        sys.exit(f"missing env key: {k}")
print(f"SOURCE_PATHS={seen['SOURCE_PATHS']}")
print(f"CHECKPOINT_PATH={seen['CHECKPOINT_PATH']}")
print(f"GCL_PROJECT_ID={seen['GCL_PROJECT_ID']}")
print(f"GCL_LOG_NAME={seen['GCL_LOG_NAME']}")
PY
# shellcheck disable=SC1091
. "$EVIDENCE_DIR/config"
[ "$GCL_PROJECT_ID" = "$EXPECTED_GCL_PROJECT" ] || die "GCL_PROJECT_ID=$GCL_PROJECT_ID, expected staging $EXPECTED_GCL_PROJECT"
[ "$GCL_LOG_NAME" = "$EXPECTED_GCL_LOG" ] || die "GCL_LOG_NAME=$GCL_LOG_NAME, expected staging $EXPECTED_GCL_LOG"
SOURCE_PATH="$(printf '%s' "$SOURCE_PATHS" | awk -F, '{print $1}')"
[ -n "$SOURCE_PATH" ] || die "SOURCE_PATHS is empty"
log "[OK] staging config: source=$SOURCE_PATH checkpoint=$CHECKPOINT_PATH project=$GCL_PROJECT_ID log=$GCL_LOG_NAME"

# Process proof: ActiveState + numeric MainPID + digest of /proc/<pid>/exe.
process_digest() {
  remote_assert "set -eu
state=\$(systemctl show -p ActiveState --value $SERVICE_NAME)
[ \"\$state\" = active ] || exit 31
pid=\$(systemctl show -p MainPID --value $SERVICE_NAME)
case \"\$pid\" in ''|*[!0-9]*) exit 32;; esac
[ \"\$pid\" -gt 0 ] || exit 33
sha256sum /proc/\$pid/exe | awk '{print \$1}'"
}
PRE_DIGEST="$(process_digest)" || die "pre-drill process proof failed"
log "pre-drill process digest=$PRE_DIGEST"

# --- Step 4: forced health-failure drill -----------------------------------
log "[4/7] Direct deploy.sh with HEALTH_CHECK_CMD='false'"
verify_lease "before drill deploy"
SHA="$(git rev-parse HEAD)"
set +e
SSH_TRANSPORT=gcp_iap GCP_PROJECT="$GCP_PROJECT" GCP_ZONE="$GCP_ZONE" \
  TRADER_HOST="$TARGET_INSTANCE" SERVICE_NAME="$SERVICE_NAME" \
  INSTALL_DIR="$INSTALL_DIR" BINARY_NAME="$BINARY_NAME" \
  REMOTE_SUDO='sudo -n' \
  HEALTH_CHECK_CMD='false' HEALTH_CHECK_SECS=5 \
  ./deploy/deploy.sh "$SHA" >"$DRILL_LOG" 2>&1
DRILL_EXIT=$?
set -e
cat "$DRILL_LOG" >>"$LOG_FILE"
INSTALL_RESULT="$(grep -E '^INSTALL_RESULT rollback=(restored|failed|first_install_stopped|none)$' "$DRILL_LOG" | tail -n 1 || true)"
log "DRILL_EXIT=$DRILL_EXIT INSTALL_RESULT=$INSTALL_RESULT (transcript: $DRILL_LOG)"
[ "$DRILL_EXIT" -ne 0 ] || die "drill unexpectedly succeeded; health failure was not injected"
grep -q "install: health check failed for sha=$SHA" "$DRILL_LOG" \
  || die "no exact health-check failure evidence in this run's transcript"
[ "$INSTALL_RESULT" = "INSTALL_RESULT rollback=restored" ] \
  || die "expected rollback=restored, got: ${INSTALL_RESULT:-<none>}"
POST_DIGEST="$(process_digest)" || die "post-drill process proof failed"
[ "$POST_DIGEST" = "$PRE_DIGEST" ] || die "running process digest not restored: pre=$PRE_DIGEST post=$POST_DIGEST"
log "[OK] forced health failure rolled back; process digest restored ($POST_DIGEST)"

# --- Step 5: canary ---------------------------------------------------------
log "[5/7] Canary under the same reservation"
verify_lease "before canary append"
CANARY_ID="snap-drill-${RESERVATION_RUN_ID}-$(python3 -c 'import secrets; print(secrets.token_hex(4))')"
# Append as the service UID to the existing regular non-symlink source
# with O_APPEND|O_NOFOLLOW and no O_CREAT; validate the final line
# first; record dev:ino and end byte.
remote_assert "sudo -n -u $SVC_USER python3 - $SOURCE_PATH $CHECKPOINT_PATH $SVC_USER $CANARY_ID <<'PYEOF'
import json, os, sys
path, ckpt_path, user, canary_id = sys.argv[1:5]
st = os.lstat(path)
if not os.path.isfile(path) or os.path.islink(path):
    sys.exit(34)
with open(path, 'rb') as f:
    f.seek(0, os.SEEK_END); size = f.tell()
    f.seek(max(0, size - 4096))
    tail = f.read().splitlines()
    if tail:
        try: json.loads(tail[-1])
        except Exception: sys.exit(35)
fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_NOFOLLOW)
try:
    os.write(fd, (json.dumps({'canary_id': canary_id, 'level': 'INFO', 'msg': 'drill canary'}) + '\n').encode())
finally:
    os.close(fd)
st2 = os.lstat(path)
print(f\"{st.st_dev}:{st.st_ino} {st2.st_size}\")
PYEOF" >"$EVIDENCE_DIR/canary-append" \
  || die "canary append failed (source missing/symlink, bad final line, or not writable as service user)"
read -r CANARY_DEV_INO END_BYTE <"$EVIDENCE_DIR/canary-append"
log "canary $CANARY_ID appended to $SOURCE_PATH ($CANARY_DEV_INO) end_byte=$END_BYTE"

LOG_SEEN=0; WAITED=0
while [ "$WAITED" -lt 120 ]; do
  if gcloud logging read \
    "logName=projects/$GCL_PROJECT_ID/logs/$GCL_LOG_NAME AND jsonPayload.canary_id=\"$CANARY_ID\"" \
    --project="$GCL_PROJECT_ID" --freshness=10m --limit=1 \
    --format='value(timestamp)' 2>/dev/null | grep -q .; then LOG_SEEN=1; break; fi
  sleep 5; WAITED=$((WAITED + 5))
done
[ "$LOG_SEEN" = 1 ] || die "no exact Cloud Logging record for canary $CANARY_ID within 120s"

CKPT_OK=0; WAITED=0
while [ "$WAITED" -lt 120 ]; do
  _ckpt="$(remote_assert "python3 - $CHECKPOINT_PATH $SOURCE_PATH $CANARY_DEV_INO <<'PYEOF'
import json, os, sys
d = json.load(open(sys.argv[1]))['sources']
for k, v in d.items():
    if k == sys.argv[2] and f\"{os.stat(sys.argv[2]).st_dev}:{os.stat(sys.argv[2]).st_ino}\" == sys.argv[3]:
        print(v['offset']); break
PYEOF" 2>/dev/null || true)"
  [ -n "$_ckpt" ] && [ "$_ckpt" -ge "$END_BYTE" ] && { CKPT_OK=1; break; }
  sleep 5; WAITED=$((WAITED + 5))
done
[ "$CKPT_OK" = 1 ] || die "checkpoint for $SOURCE_PATH did not reach end byte $END_BYTE (last=$_ckpt)"
log "[OK] forwarding resumed: exact Cloud Logging record + checkpoint >= $END_BYTE"

# --- Step 6: stop, confirm TERMINATED, release ------------------------------
log "[6/7] Stopping VM and releasing reservation"
cleanup_vm_and_release "step-6" || die "step-6 cleanup failed; reservation retained"

# --- Step 7: summary --------------------------------------------------------
log "[7/7] Summary"
log "DRILL_EXIT=$DRILL_EXIT INSTALL_RESULT=$INSTALL_RESULT PRE_DIGEST=$PRE_DIGEST POST_DIGEST=$POST_DIGEST CANARY_ID=$CANARY_ID"
log "evidence: $EVIDENCE_DIR (drill log: $LOG_FILE, deploy transcript: $DRILL_LOG)"
log "[OK] 2.8 drill complete"
trap - EXIT
