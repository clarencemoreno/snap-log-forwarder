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
PREFLIGHT_ONLY=0
PREBUILT_BIN="${PREBUILT_BIN:-}"
PREBUILT_MANIFEST="${PREBUILT_MANIFEST:-}"

die() {
  echo "cloud-shell-deploy: ERROR cause: $*" >&2
  echo 'cloud-shell-deploy: next fix: inspect the cause above (missing env/arg or failed check), fix it, then re-run the same make target; evidence/log: '"${LOG_FILE:-<not yet created>}" >&2
  # Also write directly to the evidence log: the tee process substitution
  # is asynchronous and can drop the last lines on exit.
  if [ -n "${LOG_FILE:-}" ]; then
    printf 'cloud-shell-deploy: %s\n' "$*" >>"$LOG_FILE" 2>/dev/null || true
  fi
  exit 2
}

usage() {
  cat <<'EOF'
Usage:
  deploy/cloud-shell-deploy.sh --sha <40-hex-sha> \
    --environment <staging|production> [--confirm-production] [--dry-run-only] [--preflight-only]

--preflight-only is read-only: it reports each preflight check and exits
without building, transferring, starting the VM, or changing the runtime.
--dry-run-only and --preflight-only do not require --confirm-production
for production; live production deploys do.

Required for a live deploy:
  SNAP_DEPLOY_EVIDENCE_BUCKET  GCS bucket that receives the audit bundle

For a Mac invoking host, live deploys may provide:
  PREBUILT_BIN  Linux x86-64 binary built on titan-compiler-vm
  PREBUILT_MANIFEST  trusted manifest bound to the exact merged SHA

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
    --preflight-only)
      PREFLIGHT_ONLY=1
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
VERIFY_TIMEOUT_SECS="${VERIFY_TIMEOUT_SECS:-120}"
STAGING_AUTO_STOP_SECS="${STAGING_AUTO_STOP_SECS:-900}"
COMPILER_VM_RESERVATION_HELPER="${COMPILER_VM_RESERVATION_HELPER:-}"
# Auto-detect the reviewed Titan-Infra helper in common checkout
# locations (explicit export wins), mirroring phase2-rerun.sh.
if [ -z "$COMPILER_VM_RESERVATION_HELPER" ]; then
  COMPILER_VM_RESERVATION_HELPER="$(
    bash "$SCRIPT_DIR/resolve-titan-infra-helper.sh" 2>/dev/null
  )" || COMPILER_VM_RESERVATION_HELPER=""
  [ -n "$COMPILER_VM_RESERVATION_HELPER" ] && \
    echo "cloud-shell-deploy: COMPILER_VM_RESERVATION_HELPER auto-detected ($COMPILER_VM_RESERVATION_HELPER)" >&2
fi
unset _candidate

# Resolve the pre-authorized SSH key so `make deploy-staging` works with
# no env vars set: an explicit SNAP_SSH_KEY_FILE wins (and must be
# readable); otherwise prefer the Cloud Shell key, then id_ed25519.
if [ -n "${SNAP_SSH_KEY_FILE:-}" ]; then
  [ -r "$SNAP_SSH_KEY_FILE" ] \
    || die "SNAP_SSH_KEY_FILE=$SNAP_SSH_KEY_FILE is not readable (missing/unreadable pre-authorized key); refusing to let gcloud publish a key"
else
  for _key in "$HOME/.ssh/google_compute_engine" "$HOME/.ssh/id_ed25519"; do
    if [ -r "$_key" ]; then SNAP_SSH_KEY_FILE="$_key"; break; fi
  done
  [ -n "${SNAP_SSH_KEY_FILE:-}" ] \
    || die "no readable pre-authorized SSH key; checked \$HOME/.ssh/google_compute_engine and \$HOME/.ssh/id_ed25519 (missing env: SNAP_SSH_KEY_FILE); refusing to let gcloud publish a key"
fi
export SNAP_SSH_KEY_FILE
unset _key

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
    # Dry-run and preflight-only are not deployments: they do not require
    # --confirm-production. Live production deploys still do.
    if [ "$DRY_RUN_ONLY" = 0 ] && [ "$PREFLIGHT_ONLY" = 0 ]; then
      [ "$CONFIRM_PRODUCTION" = 1 ] || \
        die "production requires --confirm-production"
    fi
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

if [ "$DRY_RUN_ONLY" = 0 ] && [ "$PREFLIGHT_ONLY" = 0 ] && [ -z "$SNAP_DEPLOY_EVIDENCE_BUCKET" ]; then
  die "SNAP_DEPLOY_EVIDENCE_BUCKET is required for a live deploy"
fi
if [ -n "$SNAP_DEPLOY_EVIDENCE_BUCKET" ]; then
  validate_word "SNAP_DEPLOY_EVIDENCE_BUCKET" "$SNAP_DEPLOY_EVIDENCE_BUCKET"
fi

EVIDENCE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/snap-cloud-shell-deploy.XXXXXXXX")"
umask 077
LOG_FILE="$EVIDENCE_DIR/cloud-shell-deploy.log"
exec > >(tee -a "$LOG_FILE") 2>&1

upload_evidence() {
  local status="$1"
  printf '%s\n' "$status" > "$EVIDENCE_DIR/outcome.txt"
  printf '%s\n' "${FULL_SHA:-unknown}" > "$EVIDENCE_DIR/git-sha.txt"
  printf '%s\n' "$ENVIRONMENT" > "$EVIDENCE_DIR/environment.txt"
  printf '%s\n%s\n%s\n' "$GCP_PROJECT" "$GCP_ZONE" "$TARGET_INSTANCE" \
    > "$EVIDENCE_DIR/target.txt"
  cp "$REPO_DIR/deploy.log" "$EVIDENCE_DIR/repo-deploy.log" 2>/dev/null || true
  [ -n "${MANIFEST:-}" ] && cp "$MANIFEST" "$EVIDENCE_DIR/manifest.env" 2>/dev/null || true
  if [ "$DRY_RUN_ONLY" = 0 ] && [ "$PREFLIGHT_ONLY" = 0 ] && [ -n "$SNAP_DEPLOY_EVIDENCE_BUCKET" ]; then
    local destination
    destination="gs://$SNAP_DEPLOY_EVIDENCE_BUCKET/snap-log-forwarder/${FULL_SHA:-unknown}/$(date -u +%Y%m%dT%H%M%SZ)"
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
# Poll until the VM reports TERMINATED (bounded by wall clock). finish()
# must not release the reservation until shutdown is confirmed (task
# 2.5d). Each describe call is itself bounded so a hung call cannot
# defeat the overall timeout, and a nonzero describe exit never counts
# as a confirmed state.
wait_for_terminated() {
  local start=$SECONDS status rc
  # timeout(1) is a hard prerequisite: without it a hung describe call
  # would defeat the wall-clock bound. Fail closed (retain reservation).
  command -v timeout >/dev/null 2>&1 || {
    echo "timeout(1) required for TERMINATED poll; reservation retained" >&2
    return 1
  }
  while [ $((SECONDS - start)) -lt "${STAGING_STOP_TIMEOUT_SECS:-120}" ]; do
    status="$(timeout "${STAGING_STOP_POLL_SECS:-5}" gcloud compute instances describe "$TARGET_INSTANCE" \
      --project="$GCP_PROJECT" --zone="$GCP_ZONE" --format='value(status)' 2>/dev/null)"; rc=$?
    [ "$rc" -eq 0 ] && [ "$status" = TERMINATED ] && return 0
    sleep "${STAGING_STOP_POLL_SECS:-5}"
  done
  return 1
}
finish() {
  local rc=$?
  trap - EXIT
  if [ "$ENVIRONMENT" = staging ] && [ -n "$RESERVATION_RUN_ID" ]; then
    if [ "$VM_STARTED_BY_WRAPPER" = 1 ]; then
      if ! reservation_verify || ! gcloud compute instances stop "$TARGET_INSTANCE" \
        --project="$GCP_PROJECT" --zone="$GCP_ZONE" --quiet || ! wait_for_terminated; then
        echo "staging shutdown unconfirmed; reservation retained" >&2
        rc=1
      fi
    fi
    if [ "$rc" = 0 ] && [ "$SUCCESS" = 1 ]; then
      if ! gcloud compute instances set-scheduling "$TARGET_INSTANCE" \
        --project="$GCP_PROJECT" --zone="$GCP_ZONE" \
        --clear-termination-time --clear-max-run-duration \
        --clear-instance-termination-action --quiet; then
        echo "failed to clear staging STOP cap; reservation retained" >&2
        rc=1
      else
        sched_json="$(gcloud compute instances describe "$TARGET_INSTANCE" \
          --project="$GCP_PROJECT" --zone="$GCP_ZONE" \
          --format='json(scheduling)' 2>/dev/null)" || {
          echo "failed to read back cleared staging STOP cap; reservation retained" >&2
          rc=1
        }
        if [ "$rc" = 0 ]; then
          python3 -c 'import json,sys; s=json.load(sys.stdin).get("scheduling") or {}; d=s.get("maxRunDuration"); sys.exit(0 if d is None and not s.get("terminationTime") and s.get("instanceTerminationAction") in (None, "STOP") else 1)' \
            <<<"$sched_json" || {
              echo "staging STOP cap readback did not clear; reservation retained" >&2
              rc=1
            }
        fi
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
  if [ -n "${BUILD_DIR:-}" ]; then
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

# Live deploys build an amd64 artifact and must run on Linux/x86_64.
# --preflight-only and --dry-run-only build nothing and mutate nothing
# (they exit before the build step), so they may run on any host with
# gcloud, ssh, and python3 — e.g. a developer Mac.
if [ "$PREFLIGHT_ONLY" = 0 ] && [ "$DRY_RUN_ONLY" = 0 ]; then
  if [ -n "$PREBUILT_BIN" ] || [ -n "$PREBUILT_MANIFEST" ]; then
    [ -n "$PREBUILT_BIN" ] && [ -n "$PREBUILT_MANIFEST" ] \
      || die "PREBUILT_BIN and PREBUILT_MANIFEST must be provided together"
  else
    [ "$(uname -s)" = "Linux" ] || die "live deployment requires Linux or an approved prebuilt Linux artifact"
    [ "$(uname -m)" = "x86_64" ] || die "live deployment requires x86_64 or an approved prebuilt Linux artifact"
  fi
  # Cloud Shell setup may install Rust in ~/.cargo/bin before this script starts.
  if [ -x "$HOME/.cargo/bin/cargo" ]; then
    export PATH="$HOME/.cargo/bin:$PATH"
  fi
  if [ -n "$PREBUILT_BIN" ] && [ -n "$PREBUILT_MANIFEST" ]; then
    for command in git gcloud python3 file sha256sum tar mktemp ssh scp; do
      command -v "$command" >/dev/null 2>&1 || die "required command not found: $command"
    done
  else
    for command in git cargo rustc gcloud file sha256sum tar mktemp; do
      command -v "$command" >/dev/null 2>&1 || die "required command not found: $command"
    done
  fi
else
  for command in git gcloud python3 mktemp ssh scp; do
    command -v "$command" >/dev/null 2>&1 || die "required command not found: $command"
  done
fi

git -C "$REPO_DIR" fetch -q origin
git -C "$REPO_DIR" cat-file -e "${DEPLOY_SHA}^{commit}" 2>/dev/null \
  || die "unknown commit: $DEPLOY_SHA"
git -C "$REPO_DIR" merge-base --is-ancestor "$DEPLOY_SHA" origin/main \
  || die "refusing unmerged commit: $DEPLOY_SHA"
FULL_SHA="$(git -C "$REPO_DIR" rev-parse "${DEPLOY_SHA}^{commit}")"
[ "$FULL_SHA" = "$DEPLOY_SHA" ] || die "resolved SHA changed during validation"

gcloud config get-value project >/dev/null 2>&1 \
  || die "gcloud project configuration is unavailable"



remote_run() {
  # Read-only transport: an IAP tunnel plus plain ssh with a single,
  # pre-authorized key. Never `gcloud compute ssh` — it publishes the
  # caller's public key into project metadata when one is not already
  # present, which would mutate the project during --preflight-only.
  # Prerequisite: the key at $SNAP_SSH_KEY_FILE (resolved above:
  # explicit export, else ~/.ssh/google_compute_engine, then
  # ~/.ssh/id_ed25519) must already be authorized for this instance
  # (OS Login / authorized key) and the caller must have IAP tunnel
  # access. IdentitiesOnly + BatchMode refuse any other key or prompt.
  # SNAP_SSH_USER defaults to the fixed constant
  # clydemoreno_gmail_com (export SNAP_SSH_USER to override). HostKeyAlias pins host-key verification to this instance
  # across the fresh local ports each tunnel allocates.
  local key_file port tunnel_pid rc tries
  key_file="$SNAP_SSH_KEY_FILE"
  [ -r "$key_file" ] || die "remote_run requires a pre-authorized SSH key at $key_file (set SNAP_SSH_KEY_FILE); refusing to let gcloud publish a key"
  port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')" \
    || die "could not allocate a local port for the IAP tunnel"
  gcloud compute start-iap-tunnel "$TARGET_INSTANCE" 22 \
    --project="$GCP_PROJECT" --zone="$GCP_ZONE" \
    --local-host-port="127.0.0.1:$port" &
  tunnel_pid=$!
  tries=0
  while [ "$tries" -lt 120 ]; do
    if python3 -c "import socket, sys; s = socket.socket(); s.settimeout(1); sys.exit(0 if s.connect_ex(('127.0.0.1', $port)) == 0 else 1)" 2>/dev/null; then
      break
    fi
    tries=$((tries + 1))
    sleep 0.25
  done
  if [ "$tries" -ge 120 ]; then
    kill "$tunnel_pid" 2>/dev/null || true
    wait "$tunnel_pid" 2>/dev/null || true
    # Return failure, not die: callers such as schedule_staging_auto_stop
    # retry while the VM finishes booting; a hard exit here would burn
    # the whole retry budget on the first attempt.
    echo "cloud-shell-deploy: IAP tunnel to $TARGET_INSTANCE did not become ready" >&2
    return 1
  fi
  local ssh_user
  # Fixed default so bare `make deploy-staging` works with no env vars
  # set; export SNAP_SSH_USER to override.
  ssh_user="${SNAP_SSH_USER:-clydemoreno_gmail_com}"
  # Script on stdin via `bash -s --`; args cross only via printf %q.
  local remote_cmd arg
  remote_cmd="bash -s --"
  for arg in "${@:2}"; do remote_cmd+=" $(printf '%q' "$arg")"; done
  rc=0
  printf '%s\n' "$1" | ssh -i "$key_file" -o IdentitiesOnly=yes -o BatchMode=yes \
    -o StrictHostKeyChecking=accept-new \
    -o HostKeyAlias="$GCP_PROJECT-$GCP_ZONE-$TARGET_INSTANCE" \
    -p "$port" "$ssh_user@127.0.0.1" "$remote_cmd" || rc=$?
  kill "$tunnel_pid" 2>/dev/null || true
  wait "$tunnel_pid" 2>/dev/null || true
  return "$rc"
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
      # 2.5b decision: require TERMINATED before a live deploy (operator
      # stops first). Refusing here means no auto-stop timer is armed;
      # the operator owns the already-running VM.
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
        --clear-instance-termination-action \
        --quiet \
        || die "failed to clear stale termination schedule on $TARGET_INSTANCE"
      reservation_verify || die "compiler VM reservation ownership lost"
      gcloud compute instances set-scheduling "$TARGET_INSTANCE" \
        --project="$GCP_PROJECT" \
        --zone="$GCP_ZONE" \
        --max-run-duration="${STAGING_AUTO_STOP_SECS}s" \
        --instance-termination-action=STOP \
        --quiet \
        || die "failed to arm independent GCE STOP cap"
      local sched_json
      sched_json="$(gcloud compute instances describe "$TARGET_INSTANCE" \
        --project="$GCP_PROJECT" --zone="$GCP_ZONE" \
        --format='json(scheduling)' 2>/dev/null)" \
        || die "failed to read back independent GCE STOP cap"
      python3 -c 'import json,sys; s=json.load(sys.stdin).get("scheduling") or {}; d=s.get("maxRunDuration") or {}; sys.exit(0 if str(d.get("seconds")) == sys.argv[1] and int(d.get("nanos",0)) == 0 and s.get("instanceTerminationAction") == "STOP" else 1)' \
        "$STAGING_AUTO_STOP_SECS" <<<"$sched_json" \
        || die "independent GCE STOP cap readback mismatch"
      reservation_verify || die "compiler VM reservation ownership lost after STOP cap"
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
  local waited=0 attempt_out
  attempt_out="$(mktemp)"
  while [ "$waited" -lt 120 ]; do
    reservation_verify || die "compiler VM reservation ownership lost"
    if remote_run 'set -eu
sudo -n systemd-run \
  --unit=snap-deploy-auto-stop \
  --on-active="$1"s \
  --timer-property=AccuracySec=1s \
  /usr/bin/systemctl poweroff' "$STAGING_AUTO_STOP_SECS" >"$attempt_out" 2>&1; then
      echo "[OK] Staging VM auto-stop scheduled for ${STAGING_AUTO_STOP_SECS}s"
      rm -f "$attempt_out"
      return 0
    fi
    # Keep the last attempt's output for the final failure report
    # instead of discarding it.
    sleep 5
    waited=$((waited + 5))
  done
  echo "last auto-stop attempt output:" >&2
  cat "$attempt_out" >&2
  rm -f "$attempt_out"
  die "failed to schedule staging VM auto-stop"
}

# Fail fast on a missing pre-authorized SSH key before any lifecycle
# mutation (reservation, VM start, auto-stop loop). The key was
# resolved (and exported) above; remote_run re-checks it.
[ -r "$SNAP_SSH_KEY_FILE" ] || die "pre-authorized SSH key not found at $SNAP_SSH_KEY_FILE (set SNAP_SSH_KEY_FILE, e.g. \$HOME/.ssh/google_compute_engine); refusing to let gcloud publish a key"

if [ "$ENVIRONMENT" = staging ] && [ "$PREFLIGHT_ONLY" = 0 ]; then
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
# Non-aborting preflight collector: the remote script reports every check's
# actual value as KEY=value lines and never aborts on a failed check, so a
# failure names the missing piece instead of only "remote preflight failed".
# The live gate below uses the same collector and fails if any check fails.
read -r -d '' PREFLIGHT_SCRIPT <<'EOF' || true
# snap-preflight-collector
STATE=$(systemctl show -p ActiveState --value "$1" 2>/dev/null || echo unavailable)
EXEC_PATH=$(systemctl show -p ExecStart --value "$1" 2>/dev/null | sed -n 's/.*path=\([^ ;]*\).*/\1/p' || true)
SIGNAL=$(systemctl show -p KillSignal --value "$1" 2>/dev/null || echo unavailable)
TIMEOUT=$(systemctl show -p TimeoutStopUSec --value "$1" 2>/dev/null || echo unavailable)
ENV_FILES=$(systemctl show -p EnvironmentFiles --value "$1" 2>/dev/null || echo unavailable)
if [ -d "$2" ]; then INSTALL_DIR_EXISTS=yes; else INSTALL_DIR_EXISTS=no; fi
if [ -d /run/lock/snap-deploy ]; then LOCK_DIR_EXISTS=yes; else LOCK_DIR_EXISTS=no; fi
if printf '%s\n' "$ENV_FILES" | awk -v expected="$3" '{ for (i = 1; i <= NF; i++) if ($i == expected) found = 1 } END { exit !found }'; then ENV_FILE_LISTED=yes; else ENV_FILE_LISTED=no; fi
if sudo -n test -w "$2" 2>/dev/null; then SUDO_WRITABLE=yes; else SUDO_WRITABLE=no; fi
CHECKPOINT_PATH=$(sudo -n awk -F= '$1 == "CHECKPOINT_PATH" { path = substr($0, index($0, "=") + 1) } END { print path }' "$3" 2>/dev/null || true)
CHECKPOINT_META=unavailable
case "$CHECKPOINT_PATH" in
  /*) CHECKPOINT_META=$(stat -c '%s:%Y' "$CHECKPOINT_PATH" 2>/dev/null || echo unavailable);;
esac
printf 'STATE=%s\nEXEC_PATH=%s\nSIGNAL=%s\nTIMEOUT=%s\nENV_FILES=%s\nINSTALL_DIR_EXISTS=%s\nLOCK_DIR_EXISTS=%s\nENV_FILE_LISTED=%s\nSUDO_WRITABLE=%s\nCHECKPOINT_PATH=%s\nCHECKPOINT_META=%s\n' "$STATE" "$EXEC_PATH" "$SIGNAL" "$TIMEOUT" "$ENV_FILES" "$INSTALL_DIR_EXISTS" "$LOCK_DIR_EXISTS" "$ENV_FILE_LISTED" "$SUDO_WRITABLE" "$CHECKPOINT_PATH" "$CHECKPOINT_META"
EOF
PREFLIGHT_RAW="$(remote_run "$PREFLIGHT_SCRIPT" "$SERVICE_NAME" "$INSTALL_DIR" "$ENV_FILE")" || die "remote preflight failed; runtime VM was not changed"

REMOTE_STATE=""; REMOTE_EXEC_PATH=""; REMOTE_SIGNAL=""; REMOTE_TIMEOUT=""
REMOTE_ENV_FILES=""; REMOTE_INSTALL_DIR_EXISTS=""; REMOTE_LOCK_DIR_EXISTS=""
REMOTE_ENV_FILE_LISTED=""; REMOTE_SUDO_WRITABLE=""; REMOTE_CHECKPOINT_PATH=""
REMOTE_CHECKPOINT_META=""
while IFS='=' read -r key value; do
  case "$key" in
    STATE) REMOTE_STATE="$value" ;;
    EXEC_PATH) REMOTE_EXEC_PATH="$value" ;;
    SIGNAL) REMOTE_SIGNAL="$value" ;;
    TIMEOUT) REMOTE_TIMEOUT="$value" ;;
    ENV_FILES) REMOTE_ENV_FILES="$value" ;;
    INSTALL_DIR_EXISTS) REMOTE_INSTALL_DIR_EXISTS="$value" ;;
    LOCK_DIR_EXISTS) REMOTE_LOCK_DIR_EXISTS="$value" ;;
    ENV_FILE_LISTED) REMOTE_ENV_FILE_LISTED="$value" ;;
    SUDO_WRITABLE) REMOTE_SUDO_WRITABLE="$value" ;;
    CHECKPOINT_PATH) REMOTE_CHECKPOINT_PATH="$value" ;;
    CHECKPOINT_META) REMOTE_CHECKPOINT_META="$value" ;;
  esac
done <<< "$PREFLIGHT_RAW"

PREFLIGHT_FAILED=0
report_check() { # $1=name $2=pass|fail $3=actual value
  if [ "$2" = pass ]; then
    echo "preflight: PASS $1 (actual=$3)"
  else
    echo "preflight: FAIL $1 (actual=$3)"
    PREFLIGHT_FAILED=1
  fi
}
[ "$REMOTE_INSTALL_DIR_EXISTS" = yes ] && report_check install_dir pass "$INSTALL_DIR" || report_check install_dir fail "$INSTALL_DIR (exists=$REMOTE_INSTALL_DIR_EXISTS)"
[ "$REMOTE_LOCK_DIR_EXISTS" = yes ] && report_check lock_dir pass "/run/lock/snap-deploy" || report_check lock_dir fail "/run/lock/snap-deploy (exists=$REMOTE_LOCK_DIR_EXISTS)"
[ "$REMOTE_EXEC_PATH" = "$INSTALL_DIR/$BINARY_NAME" ] && report_check exec_start pass "$REMOTE_EXEC_PATH" || report_check exec_start fail "$REMOTE_EXEC_PATH (expected $INSTALL_DIR/$BINARY_NAME)"
[ "$REMOTE_ENV_FILE_LISTED" = yes ] && report_check environment_file pass "$ENV_FILE" || report_check environment_file fail "$REMOTE_ENV_FILES (expected $ENV_FILE)"
case "$REMOTE_SIGNAL" in 2|SIGINT|INT) report_check kill_signal pass "$REMOTE_SIGNAL" ;; *) report_check kill_signal fail "$REMOTE_SIGNAL" ;; esac
# TimeoutStopUSec must be a positive, finite duration. Reject 0,
# infinity, "unavailable", and malformed values — a unit that never
# stops (or reports no timeout) must fail preflight, not pass it.
# systemd renders compound spans as space-separated components
# (e.g. "1min 30s"), so accept one or more positive components.
if [[ "$REMOTE_TIMEOUT" =~ ^(0\.[0-9]*[1-9][0-9]*|[1-9][0-9]*(\.[0-9]+)?)(usec|us|ms|msec|s|sec|m|min|h|hr|d|day|w|week)?( (0\.[0-9]*[1-9][0-9]*|[1-9][0-9]*(\.[0-9]+)?)(usec|us|ms|msec|s|sec|m|min|h|hr|d|day|w|week)?)*$ ]]; then
  report_check stop_timeout pass "$REMOTE_TIMEOUT"
else
  report_check stop_timeout fail "$REMOTE_TIMEOUT"
fi
[ "$REMOTE_SUDO_WRITABLE" = yes ] && report_check sudo_writable pass "$INSTALL_DIR" || report_check sudo_writable fail "$INSTALL_DIR (writable=$REMOTE_SUDO_WRITABLE)"
echo "preflight: INFO active_state (actual=$REMOTE_STATE)"
echo "preflight: INFO checkpoint (path=$REMOTE_CHECKPOINT_PATH meta=$REMOTE_CHECKPOINT_META)"
printf '%s\n' "$PREFLIGHT_RAW" > "$EVIDENCE_DIR/preflight.txt"
PRE_DEPLOY_CHECKPOINT_META="$REMOTE_CHECKPOINT_META"

if [ "$PREFLIGHT_ONLY" = 1 ]; then
  if [ "$PREFLIGHT_FAILED" = 1 ]; then
    echo "preflight-only: FAILED; runtime VM was not changed"
    exit 1
  fi
  echo "preflight-only: all checks passed; runtime VM was not changed"
  SUCCESS=1
  exit 0
fi
[ "$PREFLIGHT_FAILED" = 0 ] || die "remote preflight failed; runtime VM was not changed"
echo "[OK] Remote preflight: state=$REMOTE_STATE signal=$REMOTE_SIGNAL stop-timeout=$REMOTE_TIMEOUT checkpoint=$REMOTE_CHECKPOINT_META"

echo "[2/6] Running tests and building the exact merged SHA..."
if [ -n "${PREBUILT_BIN:-}" ] && [ -n "${PREBUILT_MANIFEST:-}" ]; then
  [ -f "$PREBUILT_BIN" ] && [ ! -L "$PREBUILT_BIN" ] \
    || die "prebuilt artifact is missing or symlinked"
  [ -f "$PREBUILT_MANIFEST" ] && [ ! -L "$PREBUILT_MANIFEST" ] \
    || die "prebuilt manifest is missing or symlinked"
  MANIFEST="$PREBUILT_MANIFEST"
  echo "[OK] Using compiler-VM prebuilt artifact"
else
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
fi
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

echo "[4/6] Deploying and running the reviewed atomic installer..."
if [ "$ENVIRONMENT" = staging ]; then
  reservation_verify || die "compiler VM reservation ownership lost"
fi
env "${DEPLOY_ENV[@]}" "$REPO_DIR/deploy/deploy.sh" "$FULL_SHA"
echo "[OK] Installer completed with a confirmed success marker"

echo "[5/6] Verifying the running process checksum..."
read -r -d '' VERIFY_SCRIPT <<'EOF' || true
set -eu
STATE=$(systemctl show -p ActiveState --value "$1") || exit 41
[ "$STATE" = active ] || exit 42
ENABLED=$(systemctl is-enabled "$1") || exit 43
[ "$ENABLED" = enabled ] || exit 44
PID=$(systemctl show -p MainPID --value "$1") || exit 45
case "$PID" in ''|0|*[!0-9]*) exit 46;; esac
SUM=$(sha256sum "/proc/$PID/exe" | awk '{print $1}') || exit 47
[ "$SUM" = "$2" ] || exit 48
CHECKPOINT_PATH=$(sudo -n awk -F= '$1 == "CHECKPOINT_PATH" { path = substr($0, index($0, "=") + 1) } END { print path }' "$3")
CHECKPOINT_META=unavailable
case "$CHECKPOINT_PATH" in
  /*) CHECKPOINT_META=$(stat -c '%s:%Y' "$CHECKPOINT_PATH" 2>/dev/null || true);;
esac
printf '%s|%s|%s|%s|%s\n' "$STATE" "$ENABLED" "$PID" "$SUM" "$CHECKPOINT_META"
EOF
REMOTE_RESULT="$(remote_run "$VERIFY_SCRIPT" "$SERVICE_NAME" "$ARTIFACT_SHA256" "$ENV_FILE")" || die "runtime binary verification failed after deployment"
IFS='|' read -r VERIFY_STATE VERIFY_ENABLED VERIFY_PID VERIFY_SHA VERIFY_CHECKPOINT \
  <<<"$REMOTE_RESULT"
echo "[OK] Runtime verification: state=$VERIFY_STATE enabled=$VERIFY_ENABLED pid=$VERIFY_PID sha256=$VERIFY_SHA checkpoint=$VERIFY_CHECKPOINT (pre-deploy checkpoint=$PRE_DEPLOY_CHECKPOINT_META)"

echo "[6/6] Generating a canary record and waiting for its Cloud Logging delivery..."
# Bake the canary into verification: append a uniquely identified
# synthetic record to the watched source and require that exact ID
# in Cloud Logging. A deploy with no new source lines must not pass
# on a stale or unrelated record.
CANARY_ID="snap-deploy-canary-${FULL_SHA}-$(date -u +%s)"
read -r -d '' CANARY_SCRIPT <<'EOF' || true
set -eu
SOURCE_PATH=$(sudo -n awk -F= '$1 == "SOURCE_PATHS" { print substr($0, index($0, "=") + 1) }' "$1" | awk -F, '{print $1}')
[ -n "$SOURCE_PATH" ] || exit 32
sudo -n mkdir -p "$(dirname "$SOURCE_PATH")"
printf '{"canary_id":"%s","level":"INFO","msg":"deploy canary"}\n' "$2" | sudo -n tee -a "$SOURCE_PATH" >/dev/null
EOF
remote_run "$CANARY_SCRIPT" "$ENV_FILE" "$CANARY_ID" || die "failed to append canary record to the watched source"
echo "canary_id: $CANARY_ID"
LOG_SEEN=0
WAITED=0
while [ "$WAITED" -lt "$VERIFY_TIMEOUT_SECS" ]; do
  if gcloud logging read \
    "logName=projects/$GCP_PROJECT/logs/$GCL_LOG_NAME AND jsonPayload.canary_id=\"$CANARY_ID\"" \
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
  || die "no Cloud Logging record for canary $CANARY_ID appeared within ${VERIFY_TIMEOUT_SECS}s"

# Require the checkpoint to have advanced past the pre-deploy capture:
# delivery of the canary must be reflected in the source checkpoint,
# not just in Cloud Logging.
read -r -d '' POST_CANARY_SCRIPT <<'EOF' || true
set -eu
CHECKPOINT_PATH=$(sudo -n awk -F= '$1 == "CHECKPOINT_PATH" { path = substr($0, index($0, "=") + 1) } END { print path }' "$1")
case "$CHECKPOINT_PATH" in
  /*) stat -c '%s:%Y' "$CHECKPOINT_PATH" 2>/dev/null || true;;
esac
EOF
POST_CANARY_CHECKPOINT="$(remote_run "$POST_CANARY_SCRIPT" "$ENV_FILE")" || true
# Gate: the checkpoint must be captured on both sides and must have
# advanced past the pre-deploy capture. An empty/unavailable capture
# on either side blocks the deploy — it must not pass silently.
if [ -z "${PRE_DEPLOY_CHECKPOINT_META:-}" ] || [ "$PRE_DEPLOY_CHECKPOINT_META" = unavailable ] \
  || [ -z "${POST_CANARY_CHECKPOINT:-}" ] || [ "$POST_CANARY_CHECKPOINT" = unavailable ]; then
  die "checkpoint unavailable (pre-deploy='${PRE_DEPLOY_CHECKPOINT_META:-<empty>}' post='${POST_CANARY_CHECKPOINT:-<empty>}'); next step: verify CHECKPOINT_PATH in $ENV_FILE points at a readable checkpoint file on the target, then re-run the deploy"
fi
if [ "$POST_CANARY_CHECKPOINT" = "$PRE_DEPLOY_CHECKPOINT_META" ]; then
  die "checkpoint did not advance after canary (pre-deploy=$PRE_DEPLOY_CHECKPOINT_META post=$POST_CANARY_CHECKPOINT); next step: check the service is consuming the watched source and the checkpoint file is writable, then re-run the deploy"
fi
echo "[OK] Post-deployment Cloud Logging record observed (canary $CANARY_ID, checkpoint $POST_CANARY_CHECKPOINT)"
if [ "$ENVIRONMENT" = staging ]; then
  echo "[OK] Deployment checks complete; finalizing owned VM lifecycle and evidence"
else
  echo "[OK] Deployment acceptance complete"
  upload_evidence success
  EVIDENCE_PERSISTED=1
fi
SUCCESS=1
