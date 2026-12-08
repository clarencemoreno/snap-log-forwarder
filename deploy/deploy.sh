#!/usr/bin/env bash
# deploy.sh — deploy a SHA merged to main from the compiler VM to the runtime VM.
#
# Usage: deploy/deploy.sh <sha> [--dry-run]
#
# Required environment:
#   TRADER_HOST          runtime VM: user@host (SSH transport) or GCE
#                        instance name (GCP_IAP transport)
# Environment (defaults):
#   SSH_TRANSPORT        ssh (default) | gcp_iap — how to reach TRADER_HOST
#   GCP_PROJECT          required when SSH_TRANSPORT=gcp_iap
#   GCP_ZONE             required when SSH_TRANSPORT=gcp_iap
#   REMOTE_SUDO          prefix for privileged ops on the runtime VM
#                        (e.g. 'sudo -n'); empty = run install.sh directly
#   REMOTE_STAGING_ROOT  user-writable staging root on the runtime VM
#                        (default: /tmp/snap-deploy-staging)
#   REMOTE_LOCK_DIR      fixed lock directory on the runtime VM, keyed by
#                        the canonical live path (default: /run/lock/snap-deploy)
#                        under REMOTE_SUDO this stays root-owned
#   REPO_DIR             repo to deploy from            (default: repo containing this script)
#   SERVICE_NAME         systemd service name           (default: snap-log-forwarder)
#   INSTALL_DIR          install dir on runtime VM      (default: /opt/snap)
#   BINARY_NAME          binary name                    (default: snap-log-forwarder)
#   DRAIN_TIMEOUT_SECS   drain timeout for stop         (default: 30)
#   HEALTH_CHECK_SECS    max wait for health check      (default: 15)
#   HEALTH_CHECK_CMD     health check shell command     (default: systemctl is-active)
#   DEPLOY_LOG           audit log path                 (default: $REPO_DIR/deploy.log)
#
# Security notes:
#   - The SHA must be an ancestor of origin/main; unmerged commits are refused.
#   - No secrets live here; SSH access is the operator's key on this machine.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="${REPO_DIR:-$(dirname "$SCRIPT_DIR")}"
TRADER_HOST="${TRADER_HOST:-}"
SSH_TRANSPORT="${SSH_TRANSPORT:-ssh}"
GCP_PROJECT="${GCP_PROJECT:-}"
GCP_ZONE="${GCP_ZONE:-}"
REMOTE_SUDO="${REMOTE_SUDO:-}"
SERVICE_NAME="${SERVICE_NAME:-snap-log-forwarder}"
INSTALL_DIR="${INSTALL_DIR:-/opt/snap}"
BINARY_NAME="${BINARY_NAME:-snap-log-forwarder}"
DRAIN_TIMEOUT_SECS="${DRAIN_TIMEOUT_SECS:-30}"
HEALTH_CHECK_SECS="${HEALTH_CHECK_SECS:-15}"
HEALTH_CHECK_CMD="${HEALTH_CHECK_CMD:-systemctl is-active --quiet $SERVICE_NAME}"
DEPLOY_LOG="${DEPLOY_LOG:-$REPO_DIR/deploy.log}"

die() { echo "deploy: $*" >&2; exit 2; }
log() { local line; line="$(printf '%s %s' "$(date -u +%FT%TZ)" "$*")"; echo "$line"; echo "$line" >> "$DEPLOY_LOG"; }

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'
  else shasum -a 256 "$1" | awk '{print $1}'; fi
}

# ---- remote transport ----
# Two transports reach the runtime VM. `ssh` assumes plain OpenSSH; `gcp_iap`
# tunnels through Identity-Aware Proxy via the gcloud CLI, which is the only
# route when external SSH is firewalled off. TRADER_HOST is a user@host for
# ssh and a bare GCE instance name for gcp_iap.
remote_run() {
  case "$SSH_TRANSPORT" in
    ssh)     ssh "$TRADER_HOST" "$1" ;;
    gcp_iap) gcloud compute ssh "$TRADER_HOST" --project="$GCP_PROJECT" \
               --zone="$GCP_ZONE" --tunnel-through-iap --command "$1" ;;
    *) die "unknown SSH_TRANSPORT: $SSH_TRANSPORT (expected ssh|gcp_iap)" ;;
  esac
}

remote_copy() {
  case "$SSH_TRANSPORT" in
    ssh)     scp -q "$1" "$TRADER_HOST:$2" ;;
    gcp_iap) gcloud compute scp "$1" "$TRADER_HOST:$2" --project="$GCP_PROJECT" \
               --zone="$GCP_ZONE" --tunnel-through-iap ;;
    *) die "unknown SSH_TRANSPORT: $SSH_TRANSPORT (expected ssh|gcp_iap)" ;;
  esac
}

# ---- arguments ----
[ $# -ge 1 ] || die "usage: deploy.sh <sha> [--dry-run]"
SHA="$1"; shift
DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    *) die "unknown argument: $arg" ;;
  esac
done
[ -n "$TRADER_HOST" ] || die "TRADER_HOST is required"
case "$SSH_TRANSPORT" in
  ssh) ;;
  gcp_iap)
    [ -n "$GCP_PROJECT" ] || die "GCP_PROJECT is required when SSH_TRANSPORT=gcp_iap"
    [ -n "$GCP_ZONE" ] || die "GCP_ZONE is required when SSH_TRANSPORT=gcp_iap"
    command -v gcloud >/dev/null 2>&1 || die "gcloud CLI not found on this machine"
    ;;
  *) die "unknown SSH_TRANSPORT: $SSH_TRANSPORT (expected ssh|gcp_iap)" ;;
esac

# ---- provenance gate: refuse anything not on origin/main ----
git -C "$REPO_DIR" fetch -q origin
git -C "$REPO_DIR" cat-file -e "${SHA}^{commit}" 2>/dev/null || die "unknown SHA: $SHA"
if ! git -C "$REPO_DIR" merge-base --is-ancestor "$SHA" origin/main; then
  die "refusing to deploy $SHA: not an ancestor of origin/main (unmerged commit)"
fi
log "SHA $SHA verified on origin/main"

# ---- clean build from an archive of the SHA (working tree untouched) ----
BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR"' EXIT
git -C "$REPO_DIR" archive "$SHA" | tar -x -C "$BUILD_DIR"

log "running tests at $SHA"
( cd "$BUILD_DIR" && cargo test -- --test-threads=1 )
log "building release at $SHA"
( cd "$BUILD_DIR" && cargo build --release )

BIN="$BUILD_DIR/target/release/$BINARY_NAME"
[ -f "$BIN" ] || die "release binary not found at $BIN"
SUM="$(sha256_file "$BIN")"
log "binary sha256: $SUM"

if [ "$DRY_RUN" = 1 ]; then
  log "dry-run: would transfer $BINARY_NAME ($SUM) to $TRADER_HOST:$INSTALL_DIR and install"
  exit 0
fi

# ---- transfer + verified install on the runtime VM ----
# Staging is created privately on the remote: the base is owner-checked and
# must not be a symlink, permissions are 0700 (umask 077), and each run gets
# a unique mktemp directory. The install lock lives at a fixed path inside
# that trusted base; the run directory is removed after install. Concurrent
# deploys never share or overwrite artifacts.
REMOTE_STAGING_ROOT="${REMOTE_STAGING_ROOT:-/tmp/snap-deploy-staging}"
REMOTE_LOCK_DIR="${REMOTE_LOCK_DIR:-/run/lock/snap-deploy}"
# Lock is keyed by the canonical live path so two deploys to the same target
# serialize even with different staging roots, while deploys to different
# targets never contend.
LOCK_KEY="$(printf '%s' "$INSTALL_DIR/$BINARY_NAME" | tr -c 'A-Za-z0-9' '-')"
REMOTE_LOCK="$REMOTE_LOCK_DIR/snap-deploy-$LOCK_KEY.lock"

fail_stage() { log "deploy FAILED stage=$1 sha=$SHA checksum=$SUM operator=$(whoami) rollback=none"; exit 1; }

REMOTE_STAGING="$(remote_run "umask 077
if [ -L '$REMOTE_STAGING_ROOT' ]; then echo 'deploy: staging root is a symlink; refusing' >&2; exit 1; fi
mkdir -p '$REMOTE_STAGING_ROOT' || exit 1
owner=\$(stat -c %u '$REMOTE_STAGING_ROOT' 2>/dev/null || stat -f %u '$REMOTE_STAGING_ROOT')
[ \"\$owner\" = \"\$(id -u)\" ] || { echo 'deploy: staging root not owned by the deploy user; refusing' >&2; exit 1; }
chmod 700 '$REMOTE_STAGING_ROOT' || { echo 'deploy: cannot chmod staging root to 0700; refusing' >&2; exit 1; }
mode=\$(stat -c %a '$REMOTE_STAGING_ROOT' 2>/dev/null || stat -f %Lp '$REMOTE_STAGING_ROOT')
[ \"\$mode\" = \"700\" ] || { echo \"deploy: staging root mode is '\$mode', expected 700; refusing\" >&2; exit 1; }
mktemp -d '$REMOTE_STAGING_ROOT/run.XXXXXXXX'")" || fail_stage transfer
[ -n "$REMOTE_STAGING" ] || fail_stage transfer

remote_copy "$BIN" "$REMOTE_STAGING/$BINARY_NAME.new" || fail_stage transfer
printf '%s  %s\n' "$SUM" "$BINARY_NAME.new" | \
  remote_run "cat > '$REMOTE_STAGING/$BINARY_NAME.new.sha256'" || fail_stage transfer
remote_copy "$SCRIPT_DIR/install.sh" "$REMOTE_STAGING/install.sh" || fail_stage transfer

# Installs are serialized with a remote lock in a fixed directory (root-owned
# under REMOTE_SUDO, so the deploy user cannot unlink or replace it), keyed by
# the canonical live path, and held through install and rollback (install.sh
# performs the rollback while holding it).
LOCK_PREP=""
if [ -n "$REMOTE_SUDO" ]; then
  LOCK_PREP="${REMOTE_SUDO} touch '$REMOTE_LOCK' && ${REMOTE_SUDO} chmod 0666 '$REMOTE_LOCK' || { echo 'deploy: cannot prepare lock file; refusing' >&2; exit 1; }; "
fi
REMOTE_OUT="$(remote_run "
export SHA='$SHA' INSTALL_DIR='$INSTALL_DIR' BINARY_NAME='$BINARY_NAME' STAGING_DIR='$REMOTE_STAGING' REMOTE_SUDO='$REMOTE_SUDO'
export SERVICE_NAME='$SERVICE_NAME' DRAIN_TIMEOUT_SECS='$DRAIN_TIMEOUT_SECS'
export HEALTH_CHECK_SECS='$HEALTH_CHECK_SECS' HEALTH_CHECK_CMD='$HEALTH_CHECK_CMD'
${REMOTE_SUDO:+$REMOTE_SUDO }mkdir -p '$REMOTE_LOCK_DIR' || { echo 'deploy: cannot create lock dir; refusing' >&2; exit 1; }
${LOCK_PREP}flock -n '$REMOTE_LOCK' bash '$REMOTE_STAGING/install.sh' '$SHA'" 2>&1)" && RC=0 || RC=$?
echo "$REMOTE_OUT"

# Remove the private staging run directory; the lock path stays for the next deploy.
remote_run "rm -rf '$REMOTE_STAGING'" >/dev/null 2>&1 || true

# Parse only the exact, allow-listed result marker; anything else is unknown.
MARKER="$(printf '%s\n' "$REMOTE_OUT" | grep -E '^INSTALL_RESULT rollback=(restored|failed|first_install_stopped|none)$' | tail -n 1 || true)"
if [ -n "$MARKER" ]; then ROLLBACK="${MARKER#INSTALL_RESULT rollback=}"; else ROLLBACK=unknown; fi

if [ "$RC" = 0 ]; then
  log "deploy OK sha=$SHA checksum=$SUM operator=$(whoami) rollback=$ROLLBACK"
else
  log "deploy FAILED stage=install sha=$SHA checksum=$SUM operator=$(whoami) rollback=$ROLLBACK"
  exit 1
fi
