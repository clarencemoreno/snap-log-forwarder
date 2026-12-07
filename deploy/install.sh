#!/usr/bin/env bash
# install.sh — checksum-verified install with atomic swap and rollback.
# Runs ON the runtime VM (uploaded by deploy.sh into INSTALL_DIR/staging).
#
# Usage: install.sh <sha>
#
# Environment (defaults):
#   INSTALL_DIR          (default: /opt/snap)
#   BINARY_NAME          (default: snap-log-forwarder)
#   SERVICE_NAME         (default: snap-log-forwarder)
#   DRAIN_TIMEOUT_SECS   max seconds to wait for graceful drain on stop (default: 30)
#   HEALTH_CHECK_SECS    max seconds to wait for health after start     (default: 15)
#   HEALTH_CHECK_CMD     shell command; exit 0 = healthy
#                        (default: systemctl is-active --quiet <service>)
#
# The service unit MUST set KillSignal=SIGINT: the application handles only
# SIGINT (tokio::signal::ctrl_c). A SIGTERM stop would kill without draining.
set -euo pipefail

[ $# -ge 1 ] || { echo "install: usage: install.sh <sha>" >&2; exit 2; }
SHA="$1"
INSTALL_DIR="${INSTALL_DIR:-/opt/snap}"
BINARY_NAME="${BINARY_NAME:-snap-log-forwarder}"
SERVICE_NAME="${SERVICE_NAME:-snap-log-forwarder}"
DRAIN_TIMEOUT_SECS="${DRAIN_TIMEOUT_SECS:-30}"
HEALTH_CHECK_SECS="${HEALTH_CHECK_SECS:-15}"
HEALTH_CHECK_CMD="${HEALTH_CHECK_CMD:-systemctl is-active --quiet $SERVICE_NAME}"
STAGING_DIR="${STAGING_DIR:-$INSTALL_DIR/staging}"

LIVE="$INSTALL_DIR/$BINARY_NAME"
PREV="$INSTALL_DIR/$BINARY_NAME.prev"
NEW="$STAGING_DIR/$BINARY_NAME.new"

fail() { echo "install: $*" >&2; exit 1; }

# ---- 1. verify checksum BEFORE touching the running service ----
[ -f "$NEW" ] || fail "staged binary not found: $NEW"
[ -f "$NEW.sha256" ] || fail "checksum file not found: $NEW.sha256"
( cd "$STAGING_DIR" && \
  if command -v sha256sum >/dev/null 2>&1; then sha256sum -c --status "$BINARY_NAME.new.sha256"; \
  else shasum -a 256 -c --status "$BINARY_NAME.new.sha256"; fi ) \
  || fail "checksum mismatch for $BINARY_NAME.new; running service untouched"

# ---- 2. graceful stop (SIGINT via unit KillSignal=SIGINT), bounded drain ----
WAS_RUNNING=0
systemctl is-active --quiet "$SERVICE_NAME" && WAS_RUNNING=1
if [ "$WAS_RUNNING" = 1 ]; then
  systemctl stop "$SERVICE_NAME" || fail "systemctl stop failed"
  for _ in $(seq 1 "$DRAIN_TIMEOUT_SECS"); do
    systemctl is-active --quiet "$SERVICE_NAME" || break
    sleep 1
  done
  systemctl is-active --quiet "$SERVICE_NAME" && fail "service did not drain within ${DRAIN_TIMEOUT_SECS}s"
fi

rollback() {
  echo "install: rolling back to previous binary" >&2
  if [ -f "$PREV" ]; then
    cp "$PREV" "$LIVE.rollback" && mv -f "$LIVE.rollback" "$LIVE" || true
  fi
  if [ "$WAS_RUNNING" = 1 ]; then systemctl restart "$SERVICE_NAME" || true; fi
}

# ---- 3. atomic swap: stage into INSTALL_DIR (same filesystem), then mv ----
cp "$NEW" "$LIVE.tmp" || { rollback; fail "could not stage $LIVE.tmp"; }
chmod 0755 "$LIVE.tmp"
if [ -f "$LIVE" ]; then mv "$LIVE" "$PREV"; fi
mv "$LIVE.tmp" "$LIVE" || { rollback; fail "atomic swap failed"; }

# ---- 4. start and health check ----
systemctl start "$SERVICE_NAME" || { rollback; fail "systemctl start failed"; }
HEALTHY=0
for _ in $(seq 1 "$HEALTH_CHECK_SECS"); do
  if eval "$HEALTH_CHECK_CMD"; then HEALTHY=1; break; fi
  sleep 1
done
if [ "$HEALTHY" != 1 ]; then
  rollback
  fail "health check failed for sha=$SHA; rolled back to previous binary"
fi

echo "install: OK sha=$SHA binary=$LIVE previous=$PREV"
