#!/usr/bin/env bash
# deploy.sh — deploy a SHA merged to main from the compiler VM to the runtime VM.
#
# Usage: deploy/deploy.sh <sha> [--dry-run]
#
# Required environment:
#   TRADER_HOST          user@host of the runtime VM (internal VPC IP)
# Environment (defaults):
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
# Per-run staging directory: concurrent deploys never share or overwrite artifacts.
RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)-$$"
REMOTE_STAGING="$INSTALL_DIR/staging/$RUN_ID"

fail_stage() { log "deploy FAILED stage=$1 sha=$SHA checksum=$SUM operator=$(whoami) rollback=none"; exit 1; }

ssh "$TRADER_HOST" "mkdir -p '$REMOTE_STAGING'" || fail_stage transfer
scp -q "$BIN" "$TRADER_HOST:$REMOTE_STAGING/$BINARY_NAME.new" || fail_stage transfer
printf '%s  %s\n' "$SUM" "$BINARY_NAME.new" | \
  ssh "$TRADER_HOST" "cat > '$REMOTE_STAGING/$BINARY_NAME.new.sha256'" || fail_stage transfer
scp -q "$SCRIPT_DIR/install.sh" "$TRADER_HOST:$REMOTE_STAGING/install.sh" || fail_stage transfer

# Installs are serialized with a remote lock so two deploys never swap at once.
REMOTE_OUT="$(ssh "$TRADER_HOST" \
  "SHA='$SHA' INSTALL_DIR='$INSTALL_DIR' BINARY_NAME='$BINARY_NAME' STAGING_DIR='$REMOTE_STAGING' \
   SERVICE_NAME='$SERVICE_NAME' DRAIN_TIMEOUT_SECS='$DRAIN_TIMEOUT_SECS' \
   HEALTH_CHECK_SECS='$HEALTH_CHECK_SECS' HEALTH_CHECK_CMD='$HEALTH_CHECK_CMD' \
   flock -n '$INSTALL_DIR/.install.lock' bash '$REMOTE_STAGING/install.sh' '$SHA'" 2>&1)" && RC=0 || RC=$?
echo "$REMOTE_OUT"

# Parse only the exact, allow-listed result marker; anything else is unknown.
MARKER="$(printf '%s\n' "$REMOTE_OUT" | grep -E '^INSTALL_RESULT rollback=(restored|failed|first_install_stopped|none)$' | tail -n 1 || true)"
if [ -n "$MARKER" ]; then ROLLBACK="${MARKER#INSTALL_RESULT rollback=}"; else ROLLBACK=unknown; fi

if [ "$RC" = 0 ]; then
  log "deploy OK sha=$SHA checksum=$SUM operator=$(whoami) rollback=$ROLLBACK"
else
  log "deploy FAILED stage=install sha=$SHA checksum=$SUM operator=$(whoami) rollback=$ROLLBACK"
  exit 1
fi
