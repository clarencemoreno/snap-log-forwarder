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
EXPECTED_ENV_FILE="${EXPECTED_ENV_FILE:-/etc/default/snap-log-forwarder-staging}"
EXPECTED_GCL_PROJECT="${EXPECTED_GCL_PROJECT:-$GCP_PROJECT}"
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
VM_START_ATTEMPTED=0
START_UNVERIFIED=0
START_OPERATION_NAME=""
START_REQUESTED_AT=""
CLEANUP_DONE=0

log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" | tee -a "$LOG_FILE"; }
# File-only variant: remote_assert's stdout is captured by callers
# (e.g. config.json), so readiness diagnostics must not tee there.
log_file() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" >>"$LOG_FILE"; }
STAGE="preconditions"
die() { # die <cause> [next-fix] — verbose: cause, stage, evidence, next fix
  log "drill: ERROR stage=$STAGE cause: $1"
  log "drill: evidence: $EVIDENCE_DIR (log: $LOG_FILE)"
  if [ $# -ge 2 ]; then log "drill: next fix: $2"; fi
  log "drill: next fix (default): inspect $LOG_FILE, fix the cause above, then re-run 'make drill' (no VM state was changed before step 2)"
  exit 2
}

verify_lease() { # verify_lease <context>
  python3 "$COMPILER_VM_RESERVATION_HELPER" verify --app snap \
    --run-id "$RESERVATION_RUN_ID" --generation "$RESERVATION_GENERATION" \
    >>"$LOG_FILE" 2>&1 || die "reservation ownership lost $1"
}

# One fail-closed cleanup path, used by the trap and by step 6.
# Runs at most once: the EXIT trap must not retry a release after a
# failed cleanup attempt. If the start was attempted but its result
# is uncertain, inspect the VM first: stop it if running/transitioning,
# skip the stop if already TERMINATED, retain the lease if unknown.
# A failed CLI response does not prove the GCE start request failed.
# Prefer the exact operation returned by --async. If that response was
# lost, discover only a start operation for this exact instance and time.
# A failed or ambiguous operation query is never treated as "no start".
find_start_operation() {
  local operations_json
  operations_json="$(gcloud compute operations list --project="$GCP_PROJECT" --zones="$GCP_ZONE" --format=json 2>>"$LOG_FILE")" || return 2
  printf '%s' "$operations_json" >"$EVIDENCE_DIR/start-operations.json"
  START_OPERATION_NAME="$(python3 - "$GCP_PROJECT" "$GCP_ZONE" "$TARGET_INSTANCE" "$START_REQUESTED_AT" "$EVIDENCE_DIR/start-operations.json" <<'PY'
import datetime, json, sys
project, zone, instance, requested, path = sys.argv[1:6]
try:
    ops = json.load(open(path))
    requested_dt = datetime.datetime.fromisoformat(requested.replace("Z", "+00:00"))
except Exception:
    sys.exit(2)
target = f"https://www.googleapis.com/compute/v1/projects/{project}/zones/{zone}/instances/{instance}"
matches = []
for op in ops if isinstance(ops, list) else []:
    kind = str(op.get("operationType", "")).lower()
    if not kind.endswith("start") or op.get("targetLink") != target:
        continue
    inserted = op.get("insertTime")
    try:
        inserted_dt = datetime.datetime.fromisoformat(inserted.replace("Z", "+00:00"))
    except Exception:
        continue
    if inserted_dt >= requested_dt:
        matches.append(op.get("name", ""))
if len(matches) != 1 or not matches[0]:
    sys.exit(1 if not matches else 2)
print(matches[0])
PY
  )" || return $?
  [ -n "$START_OPERATION_NAME" ] || return 1
  return 0
}

start_operation_state() {
  local operation_json
  operation_json="$(gcloud compute operations describe "$START_OPERATION_NAME" --project="$GCP_PROJECT" --zone="$GCP_ZONE" --format=json 2>>"$LOG_FILE")" || return 1
  printf '%s' "$operation_json" >"$EVIDENCE_DIR/start-operation.json"
  python3 - "$GCP_PROJECT" "$GCP_ZONE" "$TARGET_INSTANCE" "$EVIDENCE_DIR/start-operation.json" <<'PY'
import json, sys
project, zone, instance, path = sys.argv[1:5]
target = f"https://www.googleapis.com/compute/v1/projects/{project}/zones/{zone}/instances/{instance}"
try:
    op = json.load(open(path))
except Exception:
    sys.exit(1)
kind = str(op.get("operationType", "")).lower()
if not kind.endswith("start") or op.get("targetLink") != target:
    sys.exit(1)
status = str(op.get("status", "")).upper()
if status in ("PENDING", "RUNNING"):
    print("pending")
elif status == "DONE":
    print("done-error" if (op.get("error") or {}).get("errors") else "done-ok")
else:
    sys.exit(1)
PY
}

# Returns running | running-unverified | terminated | unknown. A terminated VM is considered
# definitively failed only after its exact start operation is DONE with
# an error. Missing/list/describe errors remain unknown and retain the
# cap and reservation for reconciliation.
wait_for_start_outcome() {
  local attempts="$1" sleep_secs="$2" attempt=0 status op_state lookup_rc
  while [ "$attempt" -lt "$attempts" ]; do
    if [ -z "$START_OPERATION_NAME" ]; then
      find_start_operation
      lookup_rc=$?
      if [ "$lookup_rc" -eq 2 ]; then
        status="$(gcloud compute instances describe "$TARGET_INSTANCE" --project="$GCP_PROJECT" --zone="$GCP_ZONE" --format='value(status)' 2>/dev/null)" || status="unknown"
        case "$status" in
          RUNNING|PROVISIONING|STAGING|REPAIRING) printf 'running-unverified'; return 0 ;;
        esac
        sleep "$sleep_secs"; attempt=$((attempt + 1)); continue
      fi
    fi
    if [ -n "$START_OPERATION_NAME" ]; then
      op_state="$(start_operation_state 2>/dev/null)" || op_state="unknown"
      status="$(gcloud compute instances describe "$TARGET_INSTANCE" --project="$GCP_PROJECT" --zone="$GCP_ZONE" --format='value(status)' 2>/dev/null)" || status="unknown"
      case "$op_state:$status" in
        done-ok:RUNNING) printf 'running'; return 0 ;;
        done-error:RUNNING|unknown:RUNNING) printf 'running-unverified'; return 0 ;;
        done-error:TERMINATED) printf 'terminated'; return 0 ;;
      esac
    else
      status="$(gcloud compute instances describe "$TARGET_INSTANCE" --project="$GCP_PROJECT" --zone="$GCP_ZONE" --format='value(status)' 2>/dev/null)" || status="unknown"
      case "$status" in
        RUNNING|PROVISIONING|STAGING|REPAIRING) printf 'running-unverified'; return 0 ;;
      esac
    fi
    sleep "$sleep_secs"; attempt=$((attempt + 1))
  done
  printf 'unknown'
}

reconcile_uncertain_start() {
  wait_for_start_outcome "${START_RECONCILE_ATTEMPTS:-12}" "${START_RECONCILE_SLEEP_SECS:-5}"
}

# After stopping a VM that appeared RUNNING without attributable operation
# evidence, retain the cap and reservation until the exact start operation is
# found and terminal. A terminated VM alone cannot prove a delayed start ended.
confirm_start_operation_terminal() {
  local attempts="${START_TERMINAL_ATTEMPTS:-12}" sleep_secs="${START_TERMINAL_SLEEP_SECS:-5}"
  local attempt=0 op_state status
  while [ "$attempt" -lt "$attempts" ]; do
    if [ -z "$START_OPERATION_NAME" ]; then
      find_start_operation || { sleep "$sleep_secs"; attempt=$((attempt + 1)); continue; }
    fi
    op_state="$(start_operation_state 2>/dev/null)" || op_state="unknown"
    case "$op_state" in
      done-ok|done-error)
        status="$(gcloud compute instances describe "$TARGET_INSTANCE" --project="$GCP_PROJECT" --zone="$GCP_ZONE" --format='value(status)' 2>/dev/null)" || return 1
        [ "$status" = TERMINATED ] && return 0
        return 1 ;;
      pending) ;;
      *) START_OPERATION_NAME="" ;;
    esac
    sleep "$sleep_secs"; attempt=$((attempt + 1))
  done
  return 1
}
cleanup_vm_and_release() { # cleanup_vm_and_release <context>
  local ctx="$1"
  [ "$CLEANUP_DONE" = 1 ] && return 0
  CLEANUP_DONE=1
  verify_lease "before $ctx stop"
  local state=""
  if [ "$VM_STARTED" != 1 ]; then
    if [ "$VM_START_ATTEMPTED" = 1 ]; then
      state="$(reconcile_uncertain_start)"
      case "$state" in
        terminated) state="TERMINATED"; log "drill: uncertain start reconciled as definitively failed ($ctx); skipping stop" ;;
        running) state="RUNNING"; log "drill: uncertain start reconciled as RUNNING ($ctx); stopping" ;;
        running-unverified) START_UNVERIFIED=1; state="RUNNING"; log "drill: start attribution unresolved but VM is RUNNING ($ctx); stopping and retaining cap + lease" ;;
        *) log "drill: uncertain start unresolved after 60s ($ctx); lease + stop cap retained"; return 1 ;;
      esac
    else
      state="$(gcloud compute instances describe "$TARGET_INSTANCE" \
        --project="$GCP_PROJECT" --zone="$GCP_ZONE" --format='value(status)' 2>/dev/null || true)"
      case "$state" in
        TERMINATED) log "drill: VM already TERMINATED after uncertain start ($ctx); skipping stop" ;;
        RUNNING|PROVISIONING|STAGING|REPAIRING) log "drill: VM $state after uncertain start ($ctx); stopping" ;;
        *) log "drill: VM state unknown after uncertain start (state='${state:-unavailable}'); reservation retained"; return 1 ;;
      esac
    fi
  fi
  if [ "$VM_STARTED" = 1 ] || [ "$state" != "TERMINATED" ]; then
    verify_lease "before $ctx stop after start reconciliation"
    gcloud compute instances stop "$TARGET_INSTANCE" \
      --project="$GCP_PROJECT" --zone="$GCP_ZONE" >>"$LOG_FILE" 2>&1 \
      || { log "drill: VM stop failed ($ctx); reservation retained"; return 1; }
  fi
  local waited=0 status
  while [ "$waited" -lt 120 ]; do
    status="$(gcloud compute instances describe "$TARGET_INSTANCE" \
      --project="$GCP_PROJECT" --zone="$GCP_ZONE" --format='value(status)' 2>/dev/null || true)"
    [ "$status" = "TERMINATED" ] && break
    sleep 5; waited=$((waited + 5))
  done
  [ "$status" = "TERMINATED" ] || { log "drill: VM not TERMINATED after 120s ($ctx); reservation retained"; return 1; }
  if [ "$START_UNVERIFIED" = 1 ]; then
    confirm_start_operation_terminal || { log "drill: VM stopped, but start operation is not confirmed terminal ($ctx); cap + lease retained"; return 1; }
    START_UNVERIFIED=0
  fi
  verify_lease "before $ctx scheduling clear"
  gcloud compute instances set-scheduling "$TARGET_INSTANCE" \
    --project="$GCP_PROJECT" --zone="$GCP_ZONE" \
    --clear-termination-time --clear-max-run-duration --quiet >>"$LOG_FILE" 2>&1 \
    || { log "drill: scheduling clear failed ($ctx); reservation retained"; return 1; }
  # A failed describe is an error, not empty output: parse a successful
  # structured response and confirm both schedule fields are clear.
  local sched_json
  sched_json="$(gcloud compute instances describe "$TARGET_INSTANCE" \
    --project="$GCP_PROJECT" --zone="$GCP_ZONE" \
    --format='json(scheduling)' 2>>"$LOG_FILE")" \
    || { log "drill: scheduling describe failed ($ctx); reservation retained"; return 1; }
  python3 -c 'import json,sys; s=json.load(sys.stdin).get("scheduling") or {}; sys.exit(0 if not s.get("terminationTime") and not s.get("maxRunDuration") else 1)' <<<"$sched_json" \
    || { log "drill: termination schedule still present ($sched_json); reservation retained"; return 1; }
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
  if [ "$rc" -ne 0 ] && [ "$RESERVATION_HELD" = 1 ] && { [ "$VM_STARTED" = 1 ] || [ "$VM_START_ATTEMPTED" = 1 ]; }; then
    log "drill: error (rc=$rc); fail-closed cleanup"
    cleanup_vm_and_release "error-trap" || true
  fi
}
trap cleanup_on_error EXIT

# IAP tunnel + plain ssh with the pre-authorized key. Never
# `gcloud compute ssh` (it publishes SSH keys). Mirrors deploy.sh.
#
# Readiness is bounded by ONE monotonic deadline
# (IAP_READY_DEADLINE_SECS, default 120). A tunnel that exits
# transiently (e.g. [4003 failed to connect to backend] while
# sshd boots) is reaped and relaunched under the same deadline;
# each attempt's stderr/exit code is preserved in the drill log.
# Only explicit authorization denial (403 / Permission denied /
# unauthorized in tunnel stderr) fails fast. The command runs
# exactly once, after an authenticated `ssh true` succeeds.
# Failure classes: tunnel-exited, tunnel-denied, port-not-open,
# ssh-refused, ssh-auth, ssh-other.
remote_assert() {
  local key_file port deadline poll deadline_epoch attempt last_class ready
  local tunnel_pid tunnel_err ssh_out rc launch
  key_file="$SNAP_SSH_KEY_FILE"
  [ -r "$key_file" ] || die "SNAP_SSH_KEY_FILE must point at a readable pre-authorized key"
  deadline="${IAP_READY_DEADLINE_SECS:-120}"
  poll="${IAP_READY_POLL_SECS:-1}"
  deadline_epoch=$(( $(date +%s) + deadline ))
  attempt=0; last_class="port-not-open"; ready=0; launch=0
  while [ "$(date +%s)" -lt "$deadline_epoch" ]; do
    launch=$((launch + 1))
    poll="${IAP_READY_POLL_SECS:-1}"
    port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')" \
      || die "could not allocate a local port for the IAP tunnel"
    tunnel_err="$EVIDENCE_DIR/iap-tunnel-$port.err"
    gcloud compute start-iap-tunnel "$TARGET_INSTANCE" 22 \
      --project="$GCP_PROJECT" --zone="$GCP_ZONE" \
      --local-host-port="127.0.0.1:$port" >>"$LOG_FILE" 2>"$tunnel_err" &
    tunnel_pid=$!
    log_file "drill: IAP tunnel launch $launch (port $port)"
    while [ "$(date +%s)" -lt "$deadline_epoch" ]; do
      attempt=$((attempt + 1))
      if ! kill -0 "$tunnel_pid" 2>/dev/null; then
        wait "$tunnel_pid" 2>/dev/null; rc=$?
        log_file "drill: IAP tunnel launch $launch exited (attempt $attempt, exit $rc); stderr:"
        sed 's/^/drill:   tunnel: /' "$tunnel_err" >>"$LOG_FILE" 2>/dev/null || true
        if grep -qiE '403|permission denied|unauthorized|access denied' "$tunnel_err" 2>/dev/null; then
          die "IAP tunnel authorization denied (launch $launch, exit $rc); check IAP auth / OS Login"
        fi
        last_class="tunnel-exited (exit $rc)"
        break
      fi
      if python3 -c "import socket, sys; s = socket.socket(); s.settimeout(1); sys.exit(0 if s.connect_ex(('127.0.0.1', $port)) == 0 else 1)" 2>/dev/null; then
        ssh_out="$(ssh -i "$key_file" -o IdentitiesOnly=yes -o BatchMode=yes \
          -o StrictHostKeyChecking=accept-new \
          -o HostKeyAlias="$GCP_PROJECT-$GCP_ZONE-$TARGET_INSTANCE" \
          -o ConnectTimeout=5 -p "$port" "$SNAP_SSH_USER@127.0.0.1" true 2>&1)"
        rc=$?
        if [ "$rc" -eq 0 ]; then
          log_file "drill: IAP/SSH ready (launch $launch, attempt $attempt)"
          ready=1
          break
        fi
        case "$ssh_out" in
          *"Permission denied"*) last_class="ssh-auth" ;;
          *"Connection refused"*|*"Connection timed out"*|*"Connection reset"*) last_class="ssh-refused" ;;
          *) last_class="ssh-other (rc=$rc)" ;;
        esac
        log_file "drill: readiness attempt $attempt failed: $last_class"
      fi
      /bin/sleep "$poll"
      poll=$((poll * 2)); [ "$poll" -gt 8 ] && poll=8
    done
    [ "$ready" -eq 1 ] && break
    # Tunnel exited transiently: relaunch under the same deadline.
    # (If the inner loop ended on the deadline, the outer check exits.)
  done
  if [ "$ready" -ne 1 ]; then
    kill "$tunnel_pid" 2>/dev/null || true; wait "$tunnel_pid" 2>/dev/null || true
    die "IAP/SSH readiness failed within ${deadline}s (last: $last_class); check IAP auth/firewall, guest sshd, and key/OS Login"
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
STAGE="1/7 preconditions"
log "[1/7] Preconditions"
# Defaults so `make drill-health-failure-staging` is one command after
# `git pull`: explicit exports still win. When unset, try the Cloud
# Shell key first, then the generic ed25519 key; fail with both paths
# listed if neither is readable.
if [ -n "${SNAP_SSH_KEY_FILE:-}" ]; then
  [ -r "$SNAP_SSH_KEY_FILE" ] \
    || die "SNAP_SSH_KEY_FILE=$SNAP_SSH_KEY_FILE is not readable (missing/unreadable pre-authorized key)" "export SNAP_SSH_KEY_FILE=/path/to/readable/key (e.g. \$HOME/.ssh/google_compute_engine), then re-run make drill"
else
  for _key in "$HOME/.ssh/google_compute_engine" "$HOME/.ssh/id_ed25519"; do
    if [ -r "$_key" ]; then SNAP_SSH_KEY_FILE="$_key"; break; fi
  done
  [ -n "${SNAP_SSH_KEY_FILE:-}" ] \
    || die "no readable pre-authorized SSH key; checked \$HOME/.ssh/google_compute_engine and \$HOME/.ssh/id_ed25519 (missing env: SNAP_SSH_KEY_FILE)" "export SNAP_SSH_KEY_FILE=/path/to/readable/key, then re-run make drill"
fi
if [ -z "${SNAP_SSH_USER:-}" ]; then
  # Prefer the ACTIVE credentialed account; fall back to the configured
  # account when `gcloud auth list` shows none (e.g. Cloud Shell with a
  # working token but no credentialed entry). Plain `config get-value`
  # (no --format) is the form that returns the configured account there.
  _account="$(gcloud auth list --filter=status:ACTIVE --format='value(account)' 2>/dev/null || true)"
  if [ -z "$_account" ] || [ "$_account" = "(unset)" ]; then
    _account="$(gcloud config get-value account 2>/dev/null || true)"
  fi
  [ -n "$_account" ] && [ "$_account" != "(unset)" ] \
    || die "SNAP_SSH_USER unset and no active gcloud account to derive it from (missing env: SNAP_SSH_USER / active gcloud account)" "run \`gcloud auth login\` or export SNAP_SSH_USER=<os-login-user>, then re-run make drill"
  SNAP_SSH_USER="$(printf '%s' "$_account" | tr '@.' '__')"
  log "drill: SNAP_SSH_USER derived from account ($SNAP_SSH_USER)"
fi
export SNAP_SSH_KEY_FILE SNAP_SSH_USER
[ "$GCP_PROJECT/$GCP_ZONE/$TARGET_INSTANCE" = "portfolio-manager-485109/us-central1-a/titan-compiler-vm" ] \
  || die "drill only supports the canonical shared compiler VM (GCP_PROJECT=$GCP_PROJECT GCP_ZONE=$GCP_ZONE TARGET_INSTANCE=$TARGET_INSTANCE)" "unset GCP_PROJECT/GCP_ZONE overrides (defaults portfolio-manager-485109/us-central1-a/titan-compiler-vm), then re-run make drill"
git diff --quiet && git diff --cached --quiet \
  || die "working tree is not clean (uncommitted changes would make the drill SHA ambiguous)" "commit or stash changes, then re-run make drill"
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] \
  || die "HEAD is not origin/main (drill deploys only merged main)" "git fetch origin && git checkout main && git pull, then re-run make drill"
if [ -z "${COMPILER_VM_RESERVATION_HELPER:-}" ]; then
  for _candidate in \
    "$HOME/titan-infra/scripts/compiler_vm_reservation.py" \
    "$HOME/code/titan-infra/scripts/compiler_vm_reservation.py" \
    "$HOME/projects/titan-infra/scripts/compiler_vm_reservation.py"; do
    [ -f "$_candidate" ] && { COMPILER_VM_RESERVATION_HELPER="$_candidate"; break; }
  done
fi
if [ -z "${COMPILER_VM_RESERVATION_HELPER:-}" ] || [ ! -f "$COMPILER_VM_RESERVATION_HELPER" ]; then
  die "COMPILER_VM_RESERVATION_HELPER not found (missing env: COMPILER_VM_RESERVATION_HELPER; searched \$HOME/titan-infra, \$HOME/code/titan-infra, \$HOME/projects/titan-infra for scripts/compiler_vm_reservation.py; value='${COMPILER_VM_RESERVATION_HELPER:-<unset>}')" "clone Titan-Infra (e.g. \$HOME/code/titan-infra) or export COMPILER_VM_RESERVATION_HELPER=/path/to/Titan-Infra/scripts/compiler_vm_reservation.py, then re-run make drill"
fi
VM_STATUS="$(gcloud compute instances describe "$TARGET_INSTANCE" \
  --project="$GCP_PROJECT" --zone="$GCP_ZONE" --format='value(status)' 2>/dev/null || true)"
[ "$VM_STATUS" = "TERMINATED" ] || die "staging VM is '$VM_STATUS', expected TERMINATED (drill refuses to take over a running VM)" "stop titan-compiler-vm via gcloud (or wait for its auto-stop), confirm TERMINATED, then re-run make drill"
log "[OK] preconditions: clean main, VM TERMINATED, helper=$COMPILER_VM_RESERVATION_HELPER"

# --- Step 2: acquire reservation -------------------------------------------
STAGE="2/7 acquire reservation"
log "[2/7] Acquiring reservation (--app snap)"
IDENTITY="$(python3 "$COMPILER_VM_RESERVATION_HELPER" acquire --app snap \
  --seconds "$STAGING_AUTO_STOP_SECS" 2>>"$LOG_FILE")" || die "reservation unavailable; no lifecycle mutation attempted"
read -r RESERVATION_RUN_ID RESERVATION_GENERATION <<<"$IDENTITY"
[[ "$RESERVATION_RUN_ID" =~ ^[0-9a-f]{32}$ && "$RESERVATION_GENERATION" =~ ^[1-9][0-9]*$ ]] \
  || die "invalid reservation identity: $IDENTITY"
RESERVATION_HELD=1
log "[OK] reservation run_id=$RESERVATION_RUN_ID generation=$RESERVATION_GENERATION"

# Independent GCE STOP cap: the reservation deadline is advisory,
# not an automatic shutdown. Set --max-run-duration and
# --instance-termination-action=STOP before starting the VM and
# verify both via describe (maxRunDuration is a Duration object
# with seconds/nanos, not a scalar string); never start without a
# verified cap. On failure, inspect the VM and schedule under the
# lease: if confirmed TERMINATED, clear the possibly-applied cap,
# verify both schedule fields absent, then release. If any outcome
# is uncertain, retain lease + cap.
set_stop_cap() {
  gcloud compute instances set-scheduling "$TARGET_INSTANCE" \
    --project="$GCP_PROJECT" --zone="$GCP_ZONE" \
    --max-run-duration="${STAGING_AUTO_STOP_SECS}s" \
    --instance-termination-action=STOP --quiet >>"$LOG_FILE" 2>&1 \
    || cap_failure "set"
  local sched_json
  sched_json="$(gcloud compute instances describe "$TARGET_INSTANCE" \
    --project="$GCP_PROJECT" --zone="$GCP_ZONE" \
    --format='json(scheduling)' 2>>"$LOG_FILE")" \
    || cap_failure "describe"
  python3 -c 'import json,sys; s=json.load(sys.stdin).get("scheduling") or {}; d=s.get("maxRunDuration") or {}; sys.exit(0 if str(d.get("seconds")) == sys.argv[1] and int(d.get("nanos", 0)) == 0 and s.get("instanceTerminationAction") == "STOP" else 1)' \
    "$STAGING_AUTO_STOP_SECS" <<<"$sched_json" \
    || cap_failure "verify"
  log "[OK] GCE stop cap verified: maxRunDuration=${STAGING_AUTO_STOP_SECS}s instanceTerminationAction=STOP"
}

cap_failure() { # cap_failure <stage>
  log "drill: stop cap $1 failed; inspecting VM/schedule under lease"
  local status sched_json
  status="$(gcloud compute instances describe "$TARGET_INSTANCE" \
    --project="$GCP_PROJECT" --zone="$GCP_ZONE" --format='value(status)' 2>/dev/null || true)"
  if [ "$status" != "TERMINATED" ]; then
    log "drill: VM not confirmed TERMINATED (status='${status:-unavailable}'); lease + cap retained"
    die "stop cap $1 failed; VM state uncertain"
  fi
  verify_lease "before stop-cap-$1 clear"
  gcloud compute instances set-scheduling "$TARGET_INSTANCE" \
    --project="$GCP_PROJECT" --zone="$GCP_ZONE" \
    --clear-termination-time --clear-max-run-duration --quiet >>"$LOG_FILE" 2>&1 \
    || { log "drill: cap clear failed; lease + cap retained"; die "stop cap $1 failed; cap clear failed"; }
  sched_json="$(gcloud compute instances describe "$TARGET_INSTANCE" \
    --project="$GCP_PROJECT" --zone="$GCP_ZONE" \
    --format='json(scheduling)' 2>>"$LOG_FILE")" \
    || { log "drill: cap-clear describe failed; lease + cap retained"; die "stop cap $1 failed; cap-clear describe failed"; }
  python3 -c 'import json,sys; s=json.load(sys.stdin).get("scheduling") or {}; sys.exit(0 if not s.get("terminationTime") and not s.get("maxRunDuration") else 1)' <<<"$sched_json" \
    || { log "drill: schedule still present after cap clear ($sched_json); lease + cap retained"; die "stop cap $1 failed; schedule not cleared"; }
  verify_lease "before stop-cap-$1 release"
  release_reservation "stop-cap-$1"
  die "stop cap $1 failed"
}

release_reservation() { # release_reservation <context>
  if python3 "$COMPILER_VM_RESERVATION_HELPER" release --app snap \
    --run-id "$RESERVATION_RUN_ID" --generation "$RESERVATION_GENERATION" \
    >>"$LOG_FILE" 2>&1; then
    RESERVATION_HELD=0
  else
    log "drill: reservation release failed ($1); lease retained"
  fi
}

# --- Step 3: start VM, resolve staging config ------------------------------
log "[3/7] Starting staging VM"
verify_lease "before VM start"
set_stop_cap
verify_lease "before VM start after stop-cap verification"
START_REQUESTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
VM_START_ATTEMPTED=1
if START_OPERATION_NAME="$(gcloud compute instances start "$TARGET_INSTANCE" \
  --project="$GCP_PROJECT" --zone="$GCP_ZONE" --async --format='value(name)' 2>>"$LOG_FILE")"; then
  case "$START_OPERATION_NAME" in
    ""|*[!A-Za-z0-9_-]*) START_OPERATION_NAME="" ;;
  esac
else
  case "$START_OPERATION_NAME" in
    *[!A-Za-z0-9_-]*) START_OPERATION_NAME="" ;;
  esac
fi
START_OUTCOME="$(wait_for_start_outcome "${START_WAIT_ATTEMPTS:-24}" "${START_WAIT_SLEEP_SECS:-5}")"
case "$START_OUTCOME" in
  running)
    # wait_for_start_outcome runs in a command substitution, so restore the
    # discovered operation name in the parent shell for the evidence record.
    if [ -z "$START_OPERATION_NAME" ]; then
      find_start_operation || die "confirmed start operation could not be retained for evidence"
    fi
    VM_STARTED=1; log "[OK] VM start operation completed: $START_OPERATION_NAME" ;;
  running-unverified) VM_STARTED=1; START_UNVERIFIED=1; die "VM is running but its start operation is not confirmed; cleanup will stop it and retain cap + lease until reconciliation" ;;
  terminated) die "GCE start operation definitively failed; VM remains TERMINATED" ;;
  *) die "VM start outcome unknown; stop cap and reservation retained for reconciliation" ;;
esac

# Quote a value for safe interpolation into a remote command.
q() { python3 -c 'import shlex,sys; print(shlex.quote(sys.argv[1]))' "$1"; }

# Resolve config from the unit, never from a hardcoded env path.
# Parse named properties (no --value): require exactly one approved
# staging EnvironmentFile and a nonempty unit user. Emit JSON data;
# read fields without sourcing generated shell.
remote_assert "systemctl show -p EnvironmentFiles -p User $SERVICE_NAME" \
  >"$EVIDENCE_DIR/unit-raw" \
  || die "cannot query unit EnvironmentFiles/User"
python3 - "$EXPECTED_ENV_FILE" "$EVIDENCE_DIR/unit-raw" <<'PY' >"$EVIDENCE_DIR/unit.json" \
  || die "cannot parse unit EnvironmentFiles/User"
import json, re, sys
props = {}
for line in open(sys.argv[2]):
    if "=" not in line:
        continue
    k, v = line.split("=", 1)
    props.setdefault(k, []).append(v.strip())
env_files = props.get("EnvironmentFiles", [])
if len(env_files) != 1:
    sys.exit(f"unit EnvironmentFiles {env_files!r}, expected exactly one entry")
m = re.fullmatch(r"(\S+)(?: \((ignore_errors)=(yes|no)\))?", env_files[0])
if not m:
    sys.exit(f"unrecognized EnvironmentFiles form: {env_files[0]!r}")
path, _flag, ignore_errors = m.group(1), m.group(2), m.group(3)
if path != sys.argv[1]:
    sys.exit(f"unit EnvironmentFile {path!r}, expected exactly {sys.argv[1]!r}")
if ignore_errors is not None and ignore_errors != "no":
    sys.exit(f"unit EnvironmentFile ignore_errors={ignore_errors}, expected no")
if not re.fullmatch(r"/[A-Za-z0-9_./-]+", path):
    sys.exit(f"unit EnvironmentFile is not a plain absolute path: {path!r}")
users = props.get("User", [])
if len(users) != 1 or not re.fullmatch(r"[a-z_][a-z0-9_-]*", users[0] or ""):
    sys.exit(f"unit User {users!r}, expected exactly one valid username")
print(json.dumps({"env_file": path, "user": users[0]}))
PY
ENV_FILE="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["env_file"])' "$EVIDENCE_DIR/unit.json")"
SVC_USER="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["user"])' "$EVIDENCE_DIR/unit.json")"
log "[OK] unit EnvironmentFile=$ENV_FILE User=$SVC_USER"

# Build each privileged command once. Derive the policy probe from the
# exact command string later sent over SSH, so RunAs and argv stay equal.
sudo_cmd() { # sudo_cmd <runas> <argv...>
  local runas="$1" cmd arg
  shift
  cmd="sudo -n -u $(q "$runas") --"
  for arg in "$@"; do cmd+=" $(q "$arg")"; done
  printf '%s' "$cmd"
}
probe_sudo_cmd() { # probe_sudo_cmd <runtime sudo command string>
  # Return 1 (not die) so callers can log the failing stage; callers
  # that have no finer diagnosis die with the probe message.
  local runtime_cmd="$1" probe_cmd
  probe_cmd="$(printf '%s' "$runtime_cmd" | sed 's/^sudo -n -u /sudo -n -l -u /')"
  remote_assert "$probe_cmd" >/dev/null
}

# Read the env file once with privilege, remotely; parse as data
# (never source/eval, never retain raw contents in evidence) and
# emit JSON. Validate locally: plain absolute paths, no control
# characters, staging project/log pinned.
ENV_READ_CMD="$(sudo_cmd root /usr/bin/python3 - "$ENV_FILE")"
probe_sudo_cmd "$ENV_READ_CMD" || die "sudo probe denied for runtime argv: $ENV_READ_CMD"
remote_assert "$ENV_READ_CMD <<'PYEOF'
import json, sys
seen = {}
for line in open(sys.argv[1]):
    line = line.strip()
    if not line or line.startswith('#') or '=' not in line:
        continue
    k, v = line.split('=', 1)
    if k in seen:
        sys.exit(f'duplicate env key: {k}')
    seen[k] = v
for k in ('SOURCE_PATHS', 'CHECKPOINT_PATH', 'GCL_PROJECT_ID', 'GCL_LOG_NAME'):
    if k not in seen:
        sys.exit(f'missing env key: {k}')
print(json.dumps({k: seen[k] for k in ('SOURCE_PATHS', 'CHECKPOINT_PATH', 'GCL_PROJECT_ID', 'GCL_LOG_NAME')}))
PYEOF" >"$EVIDENCE_DIR/config.json" \
  || die "staging env file is missing/duplicate/ambiguous or unreadable"
python3 - "$EVIDENCE_DIR/config.json" "$EXPECTED_GCL_PROJECT" "$EXPECTED_GCL_LOG" <<'PY' \
  || die "staging env config failed validation"
import json, re, sys
d = json.load(open(sys.argv[1]))
def plain_path(v):
    return bool(re.fullmatch(r"/[A-Za-z0-9_./-]+", v or ""))
if not plain_path(d.get("CHECKPOINT_PATH")):
    sys.exit(f"CHECKPOINT_PATH is not a plain absolute path: {d.get('CHECKPOINT_PATH')!r}")
sources = d.get("SOURCE_PATHS", "").split(",")
if not sources or not all(plain_path(s) for s in sources):
    sys.exit(f"SOURCE_PATHS is not a comma list of plain absolute paths: {d.get('SOURCE_PATHS')!r}")
if d.get("GCL_PROJECT_ID") != sys.argv[2] or d.get("GCL_LOG_NAME") != sys.argv[3]:
    sys.exit(f"staging sink mismatch: {d.get('GCL_PROJECT_ID')}/{d.get('GCL_LOG_NAME')}")
PY
# Read validated fields as data (no sourcing).
_cfg() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$EVIDENCE_DIR/config.json" "$1"; }
SOURCE_PATH="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["SOURCE_PATHS"].split(",")[0])' "$EVIDENCE_DIR/config.json")"
CHECKPOINT_PATH="$(_cfg CHECKPOINT_PATH)"
GCL_PROJECT_ID="$(_cfg GCL_PROJECT_ID)"
GCL_LOG_NAME="$(_cfg GCL_LOG_NAME)"
log "[OK] staging config: source=$SOURCE_PATH checkpoint=$CHECKPOINT_PATH project=$GCL_PROJECT_ID log=$GCL_LOG_NAME"

# Exact sudo probes for the concrete invocations below (absolute
# paths, intended RunAs identities), before any privileged use.

# Process proof: ActiveState + numeric MainPID + digest of /proc/<pid>/exe.
# Capture sha256sum success directly (pipefail); validate exactly 64
# hex characters before comparing pre/post digests.
process_digest() { # process_digest [pre-queried ActiveState]
  local pid_cmd state pid hash_cmd digest
  if [ $# -ge 1 ]; then
    state="$1"  # precondition already probed+queried it; do not re-query
  else
    local active_cmd
    active_cmd="$(sudo_cmd root /usr/bin/systemctl show -p ActiveState --value "$SERVICE_NAME")"
    probe_sudo_cmd "$active_cmd" || { log_file "drill: process proof: ActiveState sudo probe denied"; return 1; }
    state="$(remote_assert "$active_cmd")" || { log_file "drill: process proof: ActiveState query failed"; return 1; }
    [ "$state" = active ] || { log_file "drill: process proof: ActiveState=$state (expected active)"; return 1; }
  fi

  pid_cmd="$(sudo_cmd root /usr/bin/systemctl show -p MainPID --value "$SERVICE_NAME")"
  probe_sudo_cmd "$pid_cmd" || { log_file "drill: process proof: MainPID sudo probe denied"; return 1; }
  pid="$(remote_assert "$pid_cmd")" || { log_file "drill: process proof: MainPID query failed"; return 1; }
  case "$pid" in ''|*[!0-9]*) log_file "drill: process proof: MainPID not numeric: '$pid'"; return 1 ;; esac
  [ "$pid" -gt 0 ] || { log_file "drill: process proof: MainPID not positive: $pid"; return 1; }

  hash_cmd="$(sudo_cmd root /usr/bin/sha256sum "/proc/$pid/exe")"
  probe_sudo_cmd "$hash_cmd" || { log_file "drill: process proof: /proc/$pid/exe hash sudo probe denied"; return 1; }
  digest="$(remote_assert "$hash_cmd")" || { log_file "drill: process proof: /proc/$pid/exe hash query failed"; return 1; }
  [[ "$digest" =~ ^([0-9a-f]{64})[[:space:]]+(/proc/[0-9]+/exe)$ ]] || { log_file "drill: process proof: malformed hash output: '$digest'"; return 1; }
  [ "${BASH_REMATCH[2]}" = "/proc/$pid/exe" ] || { log_file "drill: process proof: hash path ${BASH_REMATCH[2]} != /proc/$pid/exe"; return 1; }
  printf '%s' "${BASH_REMATCH[1]}"
}
# Precondition: the drill proves rollback of a *prior* running install
# (rollback=restored + digest restored). Provisioning deliberately
# leaves the unit unstarted, so on a fresh staging box there is no
# process to prove — fail here with the remedy, not at the digest.
# Probe first (same invariant as every other privileged use), and
# query to a file so a remote_assert die() (tee to stdout) cannot
# pollute the captured state value.
PRE_STATE_CMD="$(sudo_cmd root /usr/bin/systemctl show -p ActiveState --value "$SERVICE_NAME")"
probe_sudo_cmd "$PRE_STATE_CMD" || die "sudo probe denied for runtime argv: $PRE_STATE_CMD"
remote_assert "$PRE_STATE_CMD" >"$EVIDENCE_DIR/pre-state.txt" 2>/dev/null || die "precondition: ActiveState query failed (see drill log); not a service-state result"
PRE_STATE="$(cat "$EVIDENCE_DIR/pre-state.txt")"
[ "$PRE_STATE" = active ] || die "precondition: staging service is not running (ActiveState=${PRE_STATE:-<empty>}); establish a verified, boot-persistent baseline first (live staging deploy 2.6, which enables the unit) — the drill requires a prior running install to roll back to"
# Boot persistence: a 2.6 install that was only started (not enabled)
# would not survive the VM stop/start this drill performs.
ENABLED_CMD="$(sudo_cmd root /usr/bin/systemctl is-enabled "$SERVICE_NAME")"
probe_sudo_cmd "$ENABLED_CMD" || die "precondition: is-enabled sudo probe denied for runtime argv: $ENABLED_CMD"
remote_assert "$ENABLED_CMD" >"$EVIDENCE_DIR/pre-enabled.txt" 2>/dev/null || die "precondition: is-enabled query failed (see drill log); not a service-state result"
PRE_ENABLED="$(cat "$EVIDENCE_DIR/pre-enabled.txt")"
[ "$PRE_ENABLED" = enabled ] || die "precondition: staging service is not enabled (is-enabled=${PRE_ENABLED:-<empty>}); establish a verified, boot-persistent baseline first (live staging deploy 2.6, which enables and verifies the unit)"
PRE_DIGEST="$(process_digest "$PRE_STATE")" || die "pre-drill process proof failed (see process-proof stage above)"
# Baseline must be the pinned recorded 2.6 artifact: KNOWN_GOOD_SHA256
# (64 hex, required) must equal BOTH the running process digest and
# the installed binary digest. Each mismatch is diagnosed separately
# so a stale pin, a wrong live file, and a wrong process are not
# conflated. This runs before any deploy/canary mutation.
KNOWN_GOOD_SHA256="${KNOWN_GOOD_SHA256:-}"
[[ "$KNOWN_GOOD_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "precondition: KNOWN_GOOD_SHA256 must be set to the recorded 2.6 artifact digest (64 lowercase hex); got '${KNOWN_GOOD_SHA256:-<unset>}'"
LIVE_HASH_CMD="$(sudo_cmd root /usr/bin/sha256sum "$INSTALL_DIR/$BINARY_NAME")"
probe_sudo_cmd "$LIVE_HASH_CMD" || die "precondition: live-binary hash sudo probe denied for runtime argv: $LIVE_HASH_CMD"
remote_assert "$LIVE_HASH_CMD" >"$EVIDENCE_DIR/pre-live-hash.txt" 2>/dev/null || die "precondition: live-binary hash query failed (see drill log)"
LIVE_DIGEST="$(awk '{print $1}' "$EVIDENCE_DIR/pre-live-hash.txt")"
[[ "$LIVE_DIGEST" =~ ^[0-9a-f]{64}$ ]] || die "precondition: malformed live-binary digest: '$LIVE_DIGEST'"
printf 'KNOWN_GOOD_SHA256=%s\nPRE_DIGEST=%s\nLIVE_DIGEST=%s\n' "$KNOWN_GOOD_SHA256" "$PRE_DIGEST" "$LIVE_DIGEST" >"$EVIDENCE_DIR/baseline-digests.txt"
[ "$PRE_DIGEST" = "$KNOWN_GOOD_SHA256" ] || die "precondition: running process digest $PRE_DIGEST != KNOWN_GOOD_SHA256 $KNOWN_GOOD_SHA256 (pinned 2.6 artifact); establish a verified, boot-persistent baseline first (live staging deploy 2.6)"
[ "$LIVE_DIGEST" = "$KNOWN_GOOD_SHA256" ] || die "precondition: live binary digest $LIVE_DIGEST != KNOWN_GOOD_SHA256 $KNOWN_GOOD_SHA256 (pinned 2.6 artifact); establish a verified, boot-persistent baseline first (live staging deploy 2.6)"
[ "$PRE_DIGEST" = "$LIVE_DIGEST" ] || die "precondition: running process digest $PRE_DIGEST != live binary digest $LIVE_DIGEST; establish a verified, boot-persistent baseline first (live staging deploy 2.6)"
log "pre-drill process digest=$PRE_DIGEST live digest=$LIVE_DIGEST known-good=$KNOWN_GOOD_SHA256 (all match pinned 2.6 artifact)"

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
POST_DIGEST="$(process_digest)" || die "post-drill process proof failed (see process-proof stage above)"
printf 'POST_DIGEST=%s\nKNOWN_GOOD_SHA256=%s\n' "$POST_DIGEST" "$KNOWN_GOOD_SHA256" >>"$EVIDENCE_DIR/baseline-digests.txt"
[ "$POST_DIGEST" = "$PRE_DIGEST" ] || die "running process digest not restored: pre=$PRE_DIGEST post=$POST_DIGEST"
[ "$POST_DIGEST" = "$KNOWN_GOOD_SHA256" ] || die "post-drill process digest $POST_DIGEST != KNOWN_GOOD_SHA256 $KNOWN_GOOD_SHA256"
log "[OK] forced health failure rolled back; process digest restored ($POST_DIGEST)"

# --- Step 5: canary ---------------------------------------------------------
log "[5/7] Canary under the same reservation"
verify_lease "before canary append"
CANARY_ID="snap-drill-${RESERVATION_RUN_ID}-$(python3 -c 'import secrets; print(secrets.token_hex(4))')"
# Append as the service UID to the existing regular non-symlink source
# with O_APPEND|O_NOFOLLOW and no O_CREAT. Verify the opened fd's
# device/inode matches the pre-open file, require the prior final
# line to be newline-terminated valid JSON, loop until the whole
# canary is written, and record the end offset from that same fd.
CANARY_CMD="$(sudo_cmd "$SVC_USER" /usr/bin/python3 - "$SOURCE_PATH" "$CANARY_ID")"
probe_sudo_cmd "$CANARY_CMD" || die "sudo probe denied for runtime argv: $CANARY_CMD"
verify_lease "before canary append after sudo probe"
remote_assert "$CANARY_CMD <<'PYEOF'
import json, os, sys
path, canary_id = sys.argv[1], sys.argv[2]
st = os.lstat(path)
if not os.path.isfile(path) or os.path.islink(path):
    sys.exit(34)
with open(path, 'rb') as f:
    f.seek(0, os.SEEK_END); size = f.tell()
    if size:
        f.seek(max(0, size - 4096))
        tail = f.read()
        if not tail.endswith(b'\n'):
            sys.exit(35)
        try: json.loads(tail.rstrip(b'\n').splitlines()[-1])
        except Exception: sys.exit(35)
fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_NOFOLLOW)
try:
    fst = os.fstat(fd)
    if (fst.st_dev, fst.st_ino) != (st.st_dev, st.st_ino):
        sys.exit(36)
    data = (json.dumps({'canary_id': canary_id, 'level': 'INFO', 'msg': 'drill canary'}) + '\n').encode()
    view = memoryview(data)
    while view:
        view = view[os.write(fd, view):]
    end = os.fstat(fd).st_size
finally:
    os.close(fd)
print(f\"{fst.st_dev}:{fst.st_ino} {end}\")
PYEOF" >"$EVIDENCE_DIR/canary-append" \
  || die "canary append failed (source missing/symlink/replaced, bad final line, or not writable as service user)"
read -r CANARY_DEV_INO END_BYTE <"$EVIDENCE_DIR/canary-append"
log "canary $CANARY_ID appended to $SOURCE_PATH ($CANARY_DEV_INO) end_byte=$END_BYTE"

# Require the exact Cloud Logging record: canary ID and source label.
LOG_SEEN=0; WAITED=0
while [ "$WAITED" -lt 120 ]; do
  if gcloud logging read \
    "logName=projects/$GCL_PROJECT_ID/logs/$GCL_LOG_NAME AND jsonPayload.canary_id=\"$CANARY_ID\"" \
    --project="$GCL_PROJECT_ID" --freshness=10m --limit=1 \
    --format='json' 2>/dev/null >"$EVIDENCE_DIR/logging-record.json" \
    && python3 - "$CANARY_ID" "$SOURCE_PATH" "$EVIDENCE_DIR/logging-record.json" <<'PY'
import json, os, sys
canary_id, source, path = sys.argv[1:4]
try:
    rec = json.load(open(path))
except Exception:
    sys.exit(1)
if isinstance(rec, list):
    rec = rec[0] if rec else {}
payload = rec.get("jsonPayload", {})
if payload.get("canary_id") != canary_id:
    sys.exit(1)
if rec.get("labels", {}).get("source") != os.path.basename(sys.argv[2]):
    sys.exit(1)
PY
  then LOG_SEEN=1; break; fi
  sleep 5; WAITED=$((WAITED + 5))
done
[ "$LOG_SEEN" = 1 ] || die "no exact Cloud Logging record for canary $CANARY_ID within 120s"

# Checkpoint must match by source path AND file_id (dev:ino), and
# reach the canary's end byte; a rotated/truncated source fails.
CKPT_OK=0; WAITED=0
while [ "$WAITED" -lt 120 ]; do
  _ckpt="$(remote_assert "python3 - $(q "$CHECKPOINT_PATH") $(q "$SOURCE_PATH") $CANARY_DEV_INO <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))['sources']
for k, v in d.items():
    if k == sys.argv[2] and v.get('file_id') == sys.argv[3]:
        print(v['offset']); break
PYEOF" 2>/dev/null || true)"
  [ -n "$_ckpt" ] && [ "$_ckpt" -ge "$END_BYTE" ] && { CKPT_OK=1; break; }
  sleep 5; WAITED=$((WAITED + 5))
done
[ "$CKPT_OK" = 1 ] || die "checkpoint for $SOURCE_PATH (file_id $CANARY_DEV_INO) did not reach end byte $END_BYTE (last=$_ckpt)"
log "[OK] forwarding resumed: exact Cloud Logging record + checkpoint >= $END_BYTE"

# --- Step 6: stop, confirm TERMINATED, release ------------------------------
log "[6/7] Stopping VM and releasing reservation"
cleanup_vm_and_release "step-6" || die "step-6 cleanup failed; reservation retained"

# --- Step 7: summary --------------------------------------------------------
log "[7/7] Summary"
log "DRILL_EXIT=$DRILL_EXIT INSTALL_RESULT=$INSTALL_RESULT PRE_DIGEST=$PRE_DIGEST POST_DIGEST=$POST_DIGEST KNOWN_GOOD_SHA256=$KNOWN_GOOD_SHA256 CANARY_ID=$CANARY_ID"
log "evidence: $EVIDENCE_DIR (drill log: $LOG_FILE, deploy transcript: $DRILL_LOG)"
log "[OK] 2.8 drill complete"
trap - EXIT
