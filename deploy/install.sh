#!/usr/bin/env bash
# install.sh — checksum-verified install with atomic swap and rollback.
# Runs ON the runtime VM (uploaded by deploy.sh into a per-run staging dir).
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
#   STAGING_DIR          per-run staging dir (default: $INSTALL_DIR/staging)
#
# The service unit MUST set KillSignal=SIGINT: the application handles only
# SIGINT (tokio::signal::ctrl_c). This script validates the effective unit
# signal before stopping anything and refuses to deploy otherwise.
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

fail() { echo "install: $*" >&2; exit 1; }

# ---- 0. validate the unit's effective stop signal BEFORE touching anything ----
EFFECTIVE_SIGNAL="$(systemctl show -p KillSignal --value "$SERVICE_NAME" 2>/dev/null || true)"
[ "$EFFECTIVE_SIGNAL" = "SIGINT" ] || fail \
  "service $SERVICE_NAME KillSignal is '${EFFECTIVE_SIGNAL:-unknown}', expected SIGINT (app drains on SIGINT only); fix the unit or set KillSignal=SIGINT"

# ---- 1. verify checksum BEFORE touching the running service ----
NEW="$STAGING_DIR/$BINARY_NAME.new"
[ -f "$NEW" ] || fail "staged binary not found: $NEW"
[ -f "$NEW.sha256" ] || fail "checksum file not found: $NEW.sha256"
( cd "$STAGING_DIR" && \
  if command -v sha256sum >/dev/null 2>&1; then sha256sum -c --status "$BINARY_NAME.new.sha256"; \
  else shasum -a 256 -c --status "$BINARY_NAME.new.sha256"; fi ) \
  || fail "checksum mismatch for $BINARY_NAME.new; running service untouched"

# ---- 2. bounded graceful stop: non-blocking stop + drain polling ----
WAS_RUNNING=0
systemctl is-active --quiet "$SERVICE_NAME" && WAS_RUNNING=1
if [ "$WAS_RUNNING" = 1 ]; then
  systemctl stop --no-block "$SERVICE_NAME" || fail "systemctl stop failed; running service untouched"
  for _ in $(seq 1 "$DRAIN_TIMEOUT_SECS"); do
    systemctl is-active --quiet "$SERVICE_NAME" || break
    sleep 1
  done
  if systemctl is-active --quiet "$SERVICE_NAME"; then
    fail "service did not drain within ${DRAIN_TIMEOUT_SECS}s; running service left untouched (no swap performed)"
  fi
fi

# ---- 3. rollback: restore .prev, restart, and VERIFY the result ----
#      First install (no .prev): stop the failed install rather than leave a
#      broken binary running; the operator must intervene.
rollback() {
  if [ -f "$PREV" ]; then
    if cp "$PREV" "$LIVE.rollback" && mv -f "$LIVE.rollback" "$LIVE" && [ -x "$LIVE" ]; then
      if [ "$WAS_RUNNING" = 1 ]; then
        systemctl restart "$SERVICE_NAME" || { echo "install: ROLLBACK FAILED: could not restart service" >&2; return 1; }
        if ! systemctl is-active --quiet "$SERVICE_NAME"; then
          echo "install: ROLLBACK FAILED: service not active after restart; operator action required" >&2
          return 1
        fi
      fi
      echo "install: rollback complete; previous binary restored and service verified running" >&2
      return 0
    fi
    echo "install: ROLLBACK FAILED: could not restore $PREV to $LIVE; operator action required" >&2
    return 1
  fi
  # First install: no previous binary. Stop the failed install so a broken
  # binary is never left serving.
  systemctl stop --no-block "$SERVICE_NAME" || true
  echo "install: no previous binary (.prev) to roll back to; failed first install stopped" >&2
  return 0
}

abort() { # abort <message>: roll back (best effort) then exit non-zero
  local msg="$1"; local rb=0
  rollback || rb=1
  echo "install: $msg" >&2
  [ "$rb" = 0 ] || echo "install: FAILED with rollback errors; operator action required" >&2
  exit 1
}

# ---- 4. atomic swap: stage into INSTALL_DIR (same filesystem), then mv ----
cp "$NEW" "$LIVE.tmp" || abort "could not stage $LIVE.tmp"
chmod 0755 "$LIVE.tmp"
if [ -f "$LIVE" ]; then mv "$LIVE" "$PREV"; fi
mv "$LIVE.tmp" "$LIVE" || abort "atomic swap failed"

# ---- 5. start and health check ----
systemctl start "$SERVICE_NAME" || abort "systemctl start failed"
HEALTHY=0
for _ in $(seq 1 "$HEALTH_CHECK_SECS"); do
  if eval "$HEALTH_CHECK_CMD"; then HEALTHY=1; break; fi
  sleep 1
done
[ "$HEALTHY" = 1 ] || abort "health check failed for sha=$SHA"

echo "install: OK sha=$SHA binary=$LIVE previous=$PREV"
