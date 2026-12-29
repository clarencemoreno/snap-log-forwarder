#!/usr/bin/env bash
# Release a retained staging reservation lease, fail-closed.
#
# Safe sequence (no force-release):
#   1. Resolve the reviewed Titan-Infra reservation helper.
#   2. Read the exact reservation identity (RESERVATION_RUN_ID /
#      RESERVATION_GENERATION env, or an identity file) and validate
#      its format.
#   3. Verify the identity against the retained reservation object.
#   4. Confirm the canonical staging VM is TERMINATED.
#   5. Clear termination time + max run duration.
#   6. Verify both scheduling fields are absent (a failed describe
#      is an error, not empty output).
#   7. Release with the exact run-id/generation.
#   8. Confirm the reservation is absent (verify now fails).
#
# Every step is logged with its exit code. Any failure stops the
# sequence and retains the lease. Production is never touched: the
# canonical staging VM is hard-coded.
set -uo pipefail

GCP_PROJECT="portfolio-manager-485109"
GCP_ZONE="us-central1-a"
TARGET_INSTANCE="titan-compiler-vm"

log() { printf '%s release-staging-lease: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
die() { log "ERROR: $*"; exit 2; }

# --- Step 1: resolve helper ---------------------------------------------
if [ -z "${COMPILER_VM_RESERVATION_HELPER:-}" ]; then
  for _candidate in \
      "$HOME/titan-infra/scripts/compiler_vm_reservation.py" \
      "$HOME/code/projects/titan-infra/scripts/compiler_vm_reservation.py" \
      "$HOME/code/titan-infra/scripts/compiler_vm_reservation.py" \
      "$HOME/Titan-Infra/scripts/compiler_vm_reservation.py"; do
    [ -f "$_candidate" ] && { COMPILER_VM_RESERVATION_HELPER="$_candidate"; break; }
  done
  if [ -z "${COMPILER_VM_RESERVATION_HELPER:-}" ]; then
    COMPILER_VM_RESERVATION_HELPER="$(find "$HOME" -maxdepth 4 -name compiler_vm_reservation.py -path '*titan-infra*' 2>/dev/null | head -1 || true)"
  fi
fi
[ -n "${COMPILER_VM_RESERVATION_HELPER:-}" ] && [ -f "$COMPILER_VM_RESERVATION_HELPER" ] \
  || die "COMPILER_VM_RESERVATION_HELPER not found; clone Titan-Infra first"
log "[1/8] helper: $COMPILER_VM_RESERVATION_HELPER"

# --- Step 2: read + validate exact identity ------------------------------
IDENTITY_FILE="${RESERVATION_IDENTITY_FILE:-evidence/phase2-rerun/.reservation-identity}"
if [ -n "${RESERVATION_RUN_ID:-}" ] && [ -n "${RESERVATION_GENERATION:-}" ]; then
  :
elif [ -f "$IDENTITY_FILE" ]; then
  read -r RESERVATION_RUN_ID RESERVATION_GENERATION < "$IDENTITY_FILE" \
    || die "cannot read identity file $IDENTITY_FILE"
else
  die "no reservation identity: set RESERVATION_RUN_ID/RESERVATION_GENERATION or provide $IDENTITY_FILE"
fi
[[ "${RESERVATION_RUN_ID:-}" =~ ^[0-9a-f]{32}$ && "${RESERVATION_GENERATION:-}" =~ ^[1-9][0-9]*$ ]] \
  || die "invalid reservation identity: run_id='${RESERVATION_RUN_ID:-}' generation='${RESERVATION_GENERATION:-}'"
log "[2/8] identity: run_id=$RESERVATION_RUN_ID generation=$RESERVATION_GENERATION"

# --- Step 3: verify against the retained object --------------------------
python3 "$COMPILER_VM_RESERVATION_HELPER" verify --app snap \
  --run-id "$RESERVATION_RUN_ID" --generation "$RESERVATION_GENERATION"
rc=$?
[ "$rc" -eq 0 ] || die "verify failed (exit $rc); lease retained"
log "[3/8] verify: exit 0 (retained object matches exact identity)"

# --- Step 4: confirm VM TERMINATED ---------------------------------------
status="$(gcloud compute instances describe "$TARGET_INSTANCE" \
  --project="$GCP_PROJECT" --zone="$GCP_ZONE" --format='value(status)' 2>/dev/null)"
rc=$?
[ "$rc" -eq 0 ] || die "VM describe failed (exit $rc); lease retained"
[ "$status" = "TERMINATED" ] || die "VM is $status, not TERMINATED; lease retained (stop it first)"
log "[4/8] VM status: TERMINATED (describe exit 0)"

# --- Step 5: clear scheduling --------------------------------------------
gcloud compute instances set-scheduling "$TARGET_INSTANCE" \
  --project="$GCP_PROJECT" --zone="$GCP_ZONE" \
  --clear-termination-time --clear-max-run-duration --quiet
rc=$?
[ "$rc" -eq 0 ] || die "scheduling clear failed (exit $rc); lease retained"
log "[5/8] scheduling clear: exit 0"

# --- Step 6: verify both schedule fields absent --------------------------
sched_json="$(gcloud compute instances describe "$TARGET_INSTANCE" \
  --project="$GCP_PROJECT" --zone="$GCP_ZONE" --format='json(scheduling)')"
rc=$?
[ "$rc" -eq 0 ] || die "scheduling describe failed (exit $rc); lease retained"
python3 -c 'import json,sys; s=json.load(sys.stdin).get("scheduling") or {}; sys.exit(0 if not s.get("terminationTime") and not s.get("maxRunDuration") else 1)' <<<"$sched_json"
rc=$?
[ "$rc" -eq 0 ] || die "schedule fields still present after clear ($sched_json); lease retained"
log "[6/8] scheduling verified clear: exit 0"

# --- Step 7: release exact identity --------------------------------------
python3 "$COMPILER_VM_RESERVATION_HELPER" release --app snap \
  --run-id "$RESERVATION_RUN_ID" --generation "$RESERVATION_GENERATION"
rc=$?
[ "$rc" -eq 0 ] || die "release failed (exit $rc); lease retained"
log "[7/8] release: exit 0"

# --- Step 8: confirm reservation absent ----------------------------------
if python3 "$COMPILER_VM_RESERVATION_HELPER" verify --app snap \
    --run-id "$RESERVATION_RUN_ID" --generation "$RESERVATION_GENERATION" >/dev/null 2>&1; then
  die "reservation still verifies after release; lease state uncertain"
fi
log "[8/8] reservation absent: verify now fails as expected"
log "release-staging-lease complete: run_id=$RESERVATION_RUN_ID generation=$RESERVATION_GENERATION"
