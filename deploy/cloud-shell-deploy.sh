#!/usr/bin/env bash
# Cloud Shell wrapper for the reviewed snap-log-forwarder deployment path.
#
# Usage:
#   deploy/cloud-shell-deploy.sh --sha <40-hex-sha> \
#     --environment <staging|production> [--confirm-production]
#
# A live deploy requires SNAP_DEPLOY_EVIDENCE_BUCKET. Use --dry-run-only to
# validate Cloud Shell, IAP, tests, the build, and manifest without transfer.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="${REPO_DIR:-$(dirname "$SCRIPT_DIR")}"
DEPLOY_SHA=""
ENVIRONMENT=""
CONFIRM_PRODUCTION=0
DRY_RUN_ONLY=0

die() {
  echo "cloud-shell-deploy: $*" >&2
  exit 2
}

usage() {
  cat <<'EOF'
Usage:
  deploy/cloud-shell-deploy.sh --sha <40-hex-sha> \
    --environment <staging|production> [--confirm-production] [--dry-run-only]

Required for a live deploy:
  SNAP_DEPLOY_EVIDENCE_BUCKET  GCS bucket that receives the audit bundle

Optional target overrides:
  GCP_PROJECT, GCP_ZONE, STAGING_INSTANCE, PRODUCTION_INSTANCE,
  SERVICE_NAME, INSTALL_DIR, ENV_FILE, BINARY_NAME, REMOTE_SUDO, GCL_LOG_NAME
  COMPILER_VM_RESERVATION_HELPER (reviewed Titan-Infra compiler_vm_reservation.py; required for live staging)
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --sha)
      [ "$#" -ge 2 ] || die "--sha requires a value"
      DEPLOY_SHA="$2"
      shift 2
      ;;
    --environment)
      [ "$#" -ge 2 ] || die "--environment requires a value"
      ENVIRONMENT="$2"
      shift 2
      ;;
    --confirm-production)
      CONFIRM_PRODUCTION=1
      shift
      ;;
    --dry-run-only)
      DRY_RUN_ONLY=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

[ -n "$DEPLOY_SHA" ] || die "--sha is required"
[ -n "$ENVIRONMENT" ] || die "--environment is required"
printf '%s' "$DEPLOY_SHA" | grep -Eq '^[0-9a-f]{40}$' \
  || die "--sha must be a full 40-character lowercase hexadecimal commit"

GCP_PROJECT="${GCP_PROJECT:-portfolio-manager-485109}"
GCP_ZONE="${GCP_ZONE:-us-central1-a}"
STAGING_INSTANCE="${STAGING_INSTANCE:-titan-compiler-vm}"
PRODUCTION_INSTANCE="${PRODUCTION_INSTANCE:-portfolio-manager-rust}"
BINARY_NAME="${BINARY_NAME:-snap-log-forwarder}"
REMOTE_SUDO="${REMOTE_SUDO:-sudo -n}"
SNAP_DEPLOY_EVIDENCE_BUCKET="${SNAP_DEPLOY_EVIDENCE_BUCKET:-}"
VERIFY_TIMEOUT_SECS="${VERIFY_TIMEOUT_SECS:-60}"
STAGING_AUTO_STOP_SECS="${STAGING_AUTO_STOP_SECS:-900}"
COMPILER_VM_RESERVATION_HELPER="${COMPILER_VM_RESERVATION_HELPER:-}"

validate_word() {
  local label="$1" value="$2"
  printf '%s' "$value" | grep -Eq '^[A-Za-z0-9_.-]+$' \
    || die "$label contains unsupported characters"
}

validate_path() {
  local label="$1" value="$2"
  printf '%s' "$value" | grep -Eq '^/[A-Za-z0-9_./-]+$' \
    || die "$label must be an absolute path with shell-safe characters"
}

case "$ENVIRONMENT" in
  staging)
    TARGET_INSTANCE="$STAGING_INSTANCE"
    SERVICE_NAME="${SERVICE_NAME:-snap-log-forwarder-staging}"
    INSTALL_DIR="${INSTALL_DIR:-/opt/snap-staging}"
    ENV_FILE="${ENV_FILE:-/etc/default/snap-log-forwarder-staging}"
    GCL_LOG_NAME="${GCL_LOG_NAME:-snap-log-forwarder-staging}"
    ;;
  production)
    TARGET_INSTANCE="$PRODUCTION_INSTANCE"
    SERVICE_NAME="${SERVICE_NAME:-snap-log-forwarder}"
    INSTALL_DIR="${INSTALL_DIR:-/opt/snap}"
    ENV_FILE="${ENV_FILE:-/etc/snap/env}"
    GCL_LOG_NAME="${GCL_LOG_NAME:-titan-trader-diagnostics}"
    [ "$CONFIRM_PRODUCTION" = 1 ] || \
      die "production requires --confirm-production"
    ;;
  *)
    die "unknown environment '$ENVIRONMENT'; expected staging or production"
    ;;
esac

validate_word "GCP_PROJECT" "$GCP_PROJECT"
validate_word "GCP_ZONE" "$GCP_ZONE"
validate_word "target instance" "$TARGET_INSTANCE"
validate_word "SERVICE_NAME" "$SERVICE_NAME"
validate_word "BINARY_NAME" "$BINARY_NAME"
validate_word "GCL_LOG_NAME" "$GCL_LOG_NAME"
validate_path "INSTALL_DIR" "$INSTALL_DIR"
validate_path "ENV_FILE" "$ENV_FILE"
[ "$REMOTE_SUDO" = "sudo -n" ] || die "REMOTE_SUDO must be exactly 'sudo -n'"
printf '%s' "$VERIFY_TIMEOUT_SECS" | grep -Eq '^[1-9][0-9]*$' \
  || die "VERIFY_TIMEOUT_SECS must be a positive integer"
printf '%s' "$STAGING_AUTO_STOP_SECS" | grep -Eq '^[1-9][0-9]*$' \
  || die "STAGING_AUTO_STOP_SECS must be a positive integer"

if [ "$DRY_RUN_ONLY" = 0 ] && [ -z "$SNAP_DEPLOY_EVIDENCE_BUCKET" ]; then
  die "SNAP_DEPLOY_EVIDENCE_BUCKET is required for a live deploy"
fi
if [ -n "$SNAP_DEPLOY_EVIDENCE_BUCKET" ]; then
  validate_word "SNAP_DEPLOY_EVIDENCE_BUCKET" "$SNAP_DEPLOY_EVIDENCE_BUCKET"
fi

[ "$(uname -s)" = "Linux" ] || die "Cloud Shell deployment requires Linux"
[ "$(uname -m)" = "x86_64" ] || die "Cloud Shell deployment requires x86_64"

# Cloud Shell setup may install Rust in ~/.cargo/bin before this script starts.
if [ -x "$HOME/.cargo/bin/cargo" ]; then
  export PATH="$HOME/.cargo/bin:$PATH"
fi

for command in git cargo rustc gcloud file sha256sum tar mktemp; do
  command -v "$command" >/dev/null 2>&1 || die "required command not found: $command"
done

git -C "$REPO_DIR" fetch -q origin
git -C "$REPO_DIR" cat-file -e "${DEPLOY_SHA}^{commit}" 2>/dev/null \
  || die "unknown commit: $DEPLOY_SHA"
git -C "$REPO_DIR" merge-base --is-ancestor "$DEPLOY_SHA" origin/main \
  || die "refusing unmerged commit: $DEPLOY_SHA"
FULL_SHA="$(git -C "$REPO_DIR" rev-parse "${DEPLOY_SHA}^{commit}")"
[ "$FULL_SHA" = "$DEPLOY_SHA" ] || die "resolved SHA changed during validation"

ACTIVE_ACCOUNT="$(gcloud auth list --filter=status:ACTIVE --format='value(account)')"
[ -n "$ACTIVE_ACCOUNT" ] || die "gcloud has no active account"
gcloud config get-value project >/dev/null 2>&1 \
  || die "gcloud project configuration is unavailable"

EVIDENCE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/snap-cloud-shell-deploy.XXXXXXXX")"
umask 077
LOG_FILE="$EVIDENCE_DIR/cloud-shell-deploy.log"
exec > >(tee -a "$LOG_FILE") 2>&1

upload_evidence() {
  local status="$1"
  printf '%s\n' "$status" > "$EVIDENCE_DIR/outcome.txt"
  printf '%s\n' "$FULL_SHA" > "$EVIDENCE_DIR/git-sha.txt"
  printf '%s\n' "$ENVIRONMENT" > "$EVIDENCE_DIR/environment.txt"
  printf '%s\n%s\n%s\n' "$GCP_PROJECT" "$GCP_ZONE" "$TARGET_INSTANCE" \
    > "$EVIDENCE_DIR/target.txt"
  cp "$REPO_DIR/deploy.log" "$EVIDENCE_DIR/repo-deploy.log" 2>/dev/null || true
  cp "$MANIFEST" "$EVIDENCE_DIR/manifest.env" 2>/dev/null || true
  if [ "$DRY_RUN_ONLY" = 0 ] && [ -n "$SNAP_DEPLOY_EVIDENCE_BUCKET" ]; then
    local destination
    destination="gs://$SNAP_DEPLOY_EVIDENCE_BUCKET/snap-log-forwarder/$FULL_SHA/$(date -u +%Y%m%dT%H%M%SZ)"
    gcloud storage cp --recursive "$EVIDENCE_DIR" "$destination" \
      || return 1
    echo "evidence destination: $destination"
  fi
  echo "local evidence: $EVIDENCE_DIR"
  return 0
}

SUCCESS=0
VM_STARTED_BY_WRAPPER=0
RESERVATION_RUN_ID=""
RESERVATION_GENERATION=""
EVIDENCE_PERSISTED=0
MANIFEST=""
BUILD_DIR=""
finish() {
  local rc=$?
  trap - EXIT
  if [ "$ENVIRONMENT" = staging ] && [ -n "$RESERVATION_RUN_ID" ]; then
    if [ "$VM_STARTED_BY_WRAPPER" = 1 ]; then
      if ! reservation_verify || ! gcloud compute instances stop "$TARGET_INSTANCE" \
        --project="$GCP_PROJECT" --zone="$GCP_ZONE" --quiet; then
        echo "staging shutdown unconfirmed; reservation retained" >&2
        rc=1
      fi
    fi
    if [ "$rc" = 0 ] && [ "$SUCCESS" = 1 ]; then
      if ! python3 "$COMPILER_VM_RESERVATION_HELPER" release --app snap \
        --run-id "$RESERVATION_RUN_ID" --generation "$RESERVATION_GENERATION"; then
        echo "reservation release unconfirmed; do not retry blindly" >&2
        rc=1
      fi
    else
      echo "failed staging run; reservation retained for operator reconciliation" >&2
    fi
  fi
  if [ "$rc" = 0 ] && [ "$SUCCESS" = 1 ] && [ "$EVIDENCE_PERSISTED" = 0 ]; then
    upload_evidence success || rc=1
  elif [ "$rc" != 0 ] || [ "$SUCCESS" != 1 ]; then
    upload_evidence failure || true
  fi
  if [ -n "$BUILD_DIR" ]; then
    rm -rf "$BUILD_DIR"
  fi
  if [ "$rc" != 0 ] || [ "$SUCCESS" != 1 ]; then
    echo "cloud-shell-deploy: failed; local evidence retained at $EVIDENCE_DIR"
    [ "$rc" = 0 ] && rc=1
  else
    echo "cloud-shell-deploy: completed; local evidence retained at $EVIDENCE_DIR"
  fi
  exit "$rc"
}
trap finish EXIT

remote_run() {
  gcloud compute ssh "$TARGET_INSTANCE" \
    --project="$GCP_PROJECT" \
    --zone="$GCP_ZONE" \
    --tunnel-through-iap \
    --quiet \
    --command "$1"
}

reservation_verify() {
  python3 "$COMPILER_VM_RESERVATION_HELPER" verify --app snap \
    --run-id "$RESERVATION_RUN_ID" --generation "$RESERVATION_GENERATION"
}

acquire_staging_reservation() {
  [ "$GCP_PROJECT/$GCP_ZONE/$TARGET_INSTANCE" = "portfolio-manager-485109/us-central1-a/titan-compiler-vm" ] \
    || die "reservation guard only supports the canonical shared compiler VM"
  [ -n "$COMPILER_VM_RESERVATION_HELPER" ] && [ -f "$COMPILER_VM_RESERVATION_HELPER" ] \
    || die "live staging requires COMPILER_VM_RESERVATION_HELPER from reviewed Titan-Infra checkout"
  local identity
  identity="$(python3 "$COMPILER_VM_RESERVATION_HELPER" acquire --app snap --seconds "$STAGING_AUTO_STOP_SECS")" \
    || die "compiler VM reservation unavailable; no lifecycle mutation attempted"
  read -r RESERVATION_RUN_ID RESERVATION_GENERATION <<<"$identity"
  [[ "$RESERVATION_RUN_ID" =~ ^[0-9a-f]{32}$ && "$RESERVATION_GENERATION" =~ ^[1-9][0-9]*$ ]] \
    || die "invalid compiler VM reservation identity"
}

start_staging_vm_if_needed() {
  local status
  status="$(gcloud compute instances describe "$TARGET_INSTANCE" \
    --project="$GCP_PROJECT" \
    --zone="$GCP_ZONE" \
    --format='value(status)' 2>/dev/null)" \
    || die "cannot inspect staging VM $TARGET_INSTANCE"

  case "$status" in
    RUNNING)
      die "refusing to take over a running staging VM"
      ;;
    TERMINATED)
      echo "Starting staging VM $TARGET_INSTANCE..."
      reservation_verify || die "compiler VM reservation ownership lost"
      echo "Clearing any stale GCE termination schedule..."
      gcloud compute instances set-scheduling "$TARGET_INSTANCE" \
        --project="$GCP_PROJECT" \
        --zone="$GCP_ZONE" \
        --clear-termination-time \
        --clear-max-run-duration \
        --quiet \
        || die "failed to clear stale termination schedule on $TARGET_INSTANCE"
      reservation_verify || die "compiler VM reservation ownership lost"
      VM_STARTED_BY_WRAPPER=1 # Start outcome can be uncertain; cleanup must reconcile.
      gcloud compute instances start "$TARGET_INSTANCE" \
        --project="$GCP_PROJECT" \
        --zone="$GCP_ZONE" \
        --quiet \
        || die "failed to start staging VM $TARGET_INSTANCE"
      ;;
    *)
      die "staging VM $TARGET_INSTANCE has unsupported state: $status"
      ;;
  esac
}

schedule_staging_auto_stop() {
  local waited=0
  while [ "$waited" -lt 120 ]; do
    reservation_verify || die "compiler VM reservation ownership lost"
    if remote_run "
set -eu
sudo -n systemd-run \
  --unit=snap-deploy-auto-stop \
  --on-active=${STAGING_AUTO_STOP_SECS}s \
  --timer-property=AccuracySec=1s \
  /usr/bin/systemctl poweroff
" 2>/dev/null; then
      echo "[OK] Staging VM auto-stop scheduled for ${STAGING_AUTO_STOP_SECS}s"
      return 0
    fi
    sleep 5
    waited=$((waited + 5))
  done
  die "failed to schedule staging VM auto-stop"
}

if [ "$ENVIRONMENT" = staging ]; then
  if [ "$DRY_RUN_ONLY" = 1 ]; then
    status="$(gcloud compute instances describe "$TARGET_INSTANCE" \
      --project="$GCP_PROJECT" --zone="$GCP_ZONE" --format='value(status)')" \
      || die "cannot inspect staging VM"
    [ "$status" = RUNNING ] || die "read-only dry run requires an already-running staging VM; VM was not started"
  else
    acquire_staging_reservation
    start_staging_vm_if_needed
    schedule_staging_auto_stop
  fi
fi

echo "deployment intent:"
echo "  environment: $ENVIRONMENT"
echo "  sha: $FULL_SHA"
echo "  target: $GCP_PROJECT/$GCP_ZONE/$TARGET_INSTANCE"
echo "  service: $SERVICE_NAME"
echo "  install: $INSTALL_DIR/$BINARY_NAME"
echo "  environment file: $ENV_FILE"

echo "[1/6] Checking GCP/IAP access and runtime service preconditions..."
PREFLIGHT="$(
  remote_run "
set -eu
STATE=\$(systemctl show -p ActiveState --value '$SERVICE_NAME')
EXEC_PATH=\$(systemctl show -p ExecStart --value '$SERVICE_NAME' | sed -n 's/.*path=\([^ ;]*\).*/\1/p')
SIGNAL=\$(systemctl show -p KillSignal --value '$SERVICE_NAME')
TIMEOUT=\$(systemctl show -p TimeoutStopUSec --value '$SERVICE_NAME')
ENV_FILES=\$(systemctl show -p EnvironmentFiles --value '$SERVICE_NAME')
[ -d '$INSTALL_DIR' ]
[ -d /run/lock/snap-deploy ]
[ \"\$EXEC_PATH\" = '$INSTALL_DIR/$BINARY_NAME' ]
printf '%s\\n' \"\$ENV_FILES\" | awk -v expected='$ENV_FILE' '{ for (i = 1; i <= NF; i++) if (\$i == expected) found = 1 } END { exit !found }'
case \"\$SIGNAL\" in 2|SIGINT|INT) ;; *) exit 21;; esac
case \"\$TIMEOUT\" in ''|0|0s|infinity) exit 22;; esac
sudo -n test -w '$INSTALL_DIR'
printf '%s|%s|%s|%s\n' \"\$STATE\" \"\$EXEC_PATH\" \"\$SIGNAL\" \"\$TIMEOUT\"
"
)" || die "remote preflight failed; runtime VM was not changed"

IFS='|' read -r REMOTE_STATE REMOTE_EXEC_PATH REMOTE_SIGNAL REMOTE_TIMEOUT \
  <<<"$PREFLIGHT"
[ -n "$REMOTE_EXEC_PATH" ] || die "remote preflight did not return an ExecStart path"
echo "[OK] Remote preflight: state=$REMOTE_STATE signal=$REMOTE_SIGNAL stop-timeout=$REMOTE_TIMEOUT"

echo "[2/6] Running tests and building the exact merged SHA..."
BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/snap-cloud-shell-build.XXXXXXXX")"
git -C "$REPO_DIR" archive "$FULL_SHA" | tar -x -C "$BUILD_DIR"
(
  cd "$BUILD_DIR"
  cargo test --locked -- --test-threads=1
  cargo build --locked --release --bin snap-log-forwarder
)
echo "[OK] Tests and release build completed"
PREBUILT_BIN="$BUILD_DIR/target/release/$BINARY_NAME"
MANIFEST="$BUILD_DIR/manifest.env"
TESTS_SUMMARY="$BUILD_DIR/tests-summary.txt"
printf '%s\n' "cargo test --locked -- --test-threads=1: passed" > "$TESTS_SUMMARY"
TESTS_SUMMARY="$TESTS_SUMMARY" \
  bash "$BUILD_DIR/deploy/make-build-manifest.sh" \
  "$PREBUILT_BIN" "$FULL_SHA" --out "$MANIFEST"
ARTIFACT_SHA256="$(sha256sum "$PREBUILT_BIN" | awk '{print $1}')"
echo "[OK] Verified-build manifest created: sha256=$ARTIFACT_SHA256"

DEPLOY_ENV=(
  "SSH_TRANSPORT=gcp_iap"
  "GCP_PROJECT=$GCP_PROJECT"
  "GCP_ZONE=$GCP_ZONE"
  "TRADER_HOST=$TARGET_INSTANCE"
  "SERVICE_NAME=$SERVICE_NAME"
  "INSTALL_DIR=$INSTALL_DIR"
  "BINARY_NAME=$BINARY_NAME"
  "REMOTE_SUDO=$REMOTE_SUDO"
  "REPO_DIR=$REPO_DIR"
  "PREBUILT_BIN=$PREBUILT_BIN"
  "PREBUILT_MANIFEST=$MANIFEST"
  "DEPLOY_LOG=$EVIDENCE_DIR/deploy.log"
)

echo "[3/6] Running the existing deploy script in dry-run mode..."
env "${DEPLOY_ENV[@]}" "$REPO_DIR/deploy/deploy.sh" "$FULL_SHA" --dry-run
echo "[OK] Deploy dry-run completed"

if [ "$DRY_RUN_ONLY" = 1 ]; then
  echo "dry-run-only completed; runtime VM was not changed"
  SUCCESS=1
  exit 0
fi

echo "live deployment summary:"
echo "  environment: $ENVIRONMENT"
echo "  sha: $FULL_SHA"
echo "  artifact sha256: $ARTIFACT_SHA256"
echo "  target: $GCP_PROJECT/$GCP_ZONE/$TARGET_INSTANCE"
printf 'Type DEPLOY to continue: '
read -r CONFIRM
[ "$CONFIRM" = "DEPLOY" ] || die "live deployment cancelled"

DEPLOYED_AT="$(date -u +%FT%TZ)"
echo "[4/6] Deploying and running the reviewed atomic installer..."
if [ "$ENVIRONMENT" = staging ]; then
  reservation_verify || die "compiler VM reservation ownership lost"
fi
env "${DEPLOY_ENV[@]}" "$REPO_DIR/deploy/deploy.sh" "$FULL_SHA"
echo "[OK] Installer completed with a confirmed success marker"

echo "[5/6] Verifying the running process checksum..."
REMOTE_RESULT="$(
  remote_run "
set -eu
STATE=\$(systemctl show -p ActiveState --value '$SERVICE_NAME')
PID=\$(systemctl show -p MainPID --value '$SERVICE_NAME')
[ \"\$STATE\" = active ]
case \"\$PID\" in ''|0|*[!0-9]*) exit 31;; esac
SUM=\$(sha256sum \"/proc/\$PID/exe\" | awk '{print \$1}')
[ \"\$SUM\" = '$ARTIFACT_SHA256' ]
CHECKPOINT_PATH=\$(sudo -n awk -F= '\$1 == \"CHECKPOINT_PATH\" { path = substr(\$0, index(\$0, \"=\") + 1) } END { print path }' '$ENV_FILE')
CHECKPOINT_META=unavailable
case \"\$CHECKPOINT_PATH\" in
  /*) CHECKPOINT_META=\$(stat -c '%s:%Y' \"\$CHECKPOINT_PATH\" 2>/dev/null || true);;
esac
printf '%s|%s|%s|%s\n' \"\$STATE\" \"\$PID\" \"\$SUM\" \"\$CHECKPOINT_META\"
"
)" || die "runtime binary verification failed after deployment"
IFS='|' read -r VERIFY_STATE VERIFY_PID VERIFY_SHA VERIFY_CHECKPOINT \
  <<<"$REMOTE_RESULT"
echo "[OK] Runtime verification: state=$VERIFY_STATE pid=$VERIFY_PID sha256=$VERIFY_SHA checkpoint=$VERIFY_CHECKPOINT"

echo "[6/6] Waiting for a post-deployment Cloud Logging record..."
LOG_SEEN=0
WAITED=0
while [ "$WAITED" -lt "$VERIFY_TIMEOUT_SECS" ]; do
  if gcloud logging read \
    "logName=projects/$GCP_PROJECT/logs/$GCL_LOG_NAME AND timestamp>=\"$DEPLOYED_AT\"" \
    --project="$GCP_PROJECT" \
    --freshness=10m \
    --limit=1 \
    --format='value(timestamp)' 2>/dev/null | grep -q .; then
    LOG_SEEN=1
    break
  fi
  sleep 5
  WAITED=$((WAITED + 5))
done
[ "$LOG_SEEN" = 1 ] \
  || die "no Cloud Logging record for $GCL_LOG_NAME appeared after $DEPLOYED_AT"

echo "[OK] Post-deployment Cloud Logging record observed"
if [ "$ENVIRONMENT" = staging ]; then
  echo "[OK] Deployment checks complete; finalizing owned VM lifecycle and evidence"
else
  echo "[OK] Deployment acceptance complete"
  upload_evidence success
  EVIDENCE_PERSISTED=1
fi
SUCCESS=1
