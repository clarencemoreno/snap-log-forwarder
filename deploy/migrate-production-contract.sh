#!/usr/bin/env bash
# Forward-only migration from the legacy production layout to the MVP runtime contract.
# This script never starts or stops a service and never creates a restoration backup.
set -euo pipefail

SERVICE_NAME="${SERVICE_NAME:-snap-log-forwarder}"
LEGACY_UNIT="${LEGACY_UNIT:-/etc/systemd/system/snap-log-forwarder.service}"
LEGACY_ENV="${LEGACY_ENV:-/etc/default/snap-log-forwarder}"
LEGACY_BIN="${LEGACY_BIN:-/usr/local/bin/snap-log-forwarder}"
NEW_ENV="${NEW_ENV:-/etc/snap/env}"
NEW_DIR="${NEW_DIR:-/opt/snap}"
NEW_BIN="${NEW_BIN:-/opt/snap/snap-log-forwarder}"
LOCK_DIR="${LOCK_DIR:-/run/lock/snap-deploy}"
TMPFILES_CONF="${TMPFILES_CONF:-/etc/tmpfiles.d/snap-deploy.conf}"
SUDO="${SUDO:-sudo -n}"
MODE="preflight"

usage() {
  cat <<'EOF'
Usage:
  deploy/migrate-production-contract.sh --preflight-only
  deploy/migrate-production-contract.sh --dry-run
  deploy/migrate-production-contract.sh --apply
EOF
}

die() {
  echo "migrate-production: ERROR: $*" >&2
  exit 1
}

for arg in "$@"; do
  case "$arg" in
    --preflight-only) MODE="preflight" ;;
    --dry-run) MODE="dry-run" ;;
    --apply) MODE="apply" ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $arg" ;;
  esac
done

$SUDO true >/dev/null 2>&1 || die "passwordless sudo required"

STATE_LINE="$($SUDO systemctl show -p ActiveState --value "$SERVICE_NAME" 2>/dev/null || true)"
EXEC_LINE="$($SUDO systemctl show -p ExecStart --value "$SERVICE_NAME" 2>/dev/null || true)"
ENV_LINE="$($SUDO systemctl show -p EnvironmentFiles --value "$SERVICE_NAME" 2>/dev/null || true)"
PID="$($SUDO systemctl show -p MainPID --value "$SERVICE_NAME" 2>/dev/null || true)"

case "$EXEC_LINE" in
  *"path=$NEW_BIN"*) die "target already matches contract at $NEW_BIN" ;;
esac

$SUDO test -f "$LEGACY_UNIT" || die "legacy unit missing: $LEGACY_UNIT"
$SUDO test -f "$LEGACY_ENV" || die "legacy EnvironmentFile missing: $LEGACY_ENV"
$SUDO test -f "$LEGACY_BIN" || die "legacy executable missing: $LEGACY_BIN"
if $SUDO test -e "$NEW_ENV"; then
  EXISTING_NEW_ENV="$($SUDO cat -- "$NEW_ENV" 2>/dev/null)" || die "cannot read partial-state EnvironmentFile: $NEW_ENV"
  [ -n "$EXISTING_NEW_ENV" ] || die "partial-state EnvironmentFile is empty: $NEW_ENV"
fi

ENV_SNAPSHOT="$($SUDO cat -- "$LEGACY_ENV" 2>/dev/null)" \
  || die "cannot read legacy EnvironmentFile"

missing=""
legacy=""
unsupported=""
duplicate=""
malformed=""
line_no=0
while IFS= read -r line; do
  line_no=$((line_no + 1))
  case "$line" in
    ""|\#*) continue ;;
  esac
  if ! printf '%s\n' "$line" | grep -qE '^[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]+$'; then
    malformed="$malformed line$line_no"
    continue
  fi
  key="${line%%=*}"
  value="${line#*=}"
  count="$(printf '%s\n' "$ENV_SNAPSHOT" | grep -c "^${key}=" || true)"
  [ "$count" -le 1 ] || duplicate="$duplicate $key"
  case "$key" in
    CLOUD_LOG_API_URL|CLOUD_LOG_API_KEY|WATCH_FILE_PATH|RUST_LOG_JSON_PATH)
      legacy="$legacy $key"
      ;;
  esac
  case "$key" in
    SINK_PROVIDER|SOURCE_PATHS|GCL_PROJECT_ID|GCL_LOG_NAME|CHECKPOINT_PATH|STARTUP_POLICY|GCL_RESOURCE_TYPE|GCL_BATCH_FLUSH_MS|POLL_INTERVAL_MS|RUST_LOG) ;;
    *) unsupported="$unsupported $key" ;;
  esac
  if [ "$key" = "SINK_PROVIDER" ] && [ "$value" != "gcp" ]; then
    die "SINK_PROVIDER is not gcp"
  fi
done <<< "$ENV_SNAPSHOT"

for key in SINK_PROVIDER SOURCE_PATHS GCL_PROJECT_ID GCL_LOG_NAME CHECKPOINT_PATH STARTUP_POLICY; do
  printf '%s\n' "$ENV_SNAPSHOT" | grep -q "^${key}=" || missing="$missing $key"
done

[ -z "$missing$legacy$duplicate$unsupported$malformed" ] \
  || die "legacy EnvironmentFile migration blocked: missing=${missing:-none} legacy=${legacy:-none} unsupported=${unsupported:-none} duplicate=${duplicate:-none} malformed=${malformed:-none}"

CHECKPOINT_PATH="$(printf '%s\n' "$ENV_SNAPSHOT" | sed -n 's/^CHECKPOINT_PATH=//p' | head -1)"
case "$CHECKPOINT_PATH" in
  /*) ;;
  *) die "checkpoint path is not absolute" ;;
esac
$SUDO test -f "$CHECKPOINT_PATH" || die "checkpoint missing: $CHECKPOINT_PATH"

case "$PID" in
  ""|0|*[!0-9]*) die "cannot verify running process MainPID" ;;
esac
RUNNING_DIGEST="$($SUDO sha256sum "/proc/$PID/exe" 2>/dev/null | awk '{print $1}')"
ON_DISK_DIGEST="$($SUDO sha256sum "$LEGACY_BIN" 2>/dev/null | awk '{print $1}')"
printf '%s' "$RUNNING_DIGEST" | grep -Eq '^[0-9a-f]{64}$' || die "cannot verify running executable digest"
[ "$RUNNING_DIGEST" = "$ON_DISK_DIGEST" ] || die "running executable digest differs from on-disk legacy binary"
if $SUDO test -e "$NEW_BIN"; then
  EXISTING_NEW_DIGEST="$($SUDO sha256sum "$NEW_BIN" 2>/dev/null | awk '{print $1}')"
  [ "$EXISTING_NEW_DIGEST" = "$RUNNING_DIGEST" ] || die "partial-state executable digest mismatch: $NEW_BIN"
fi

UNIT_SNAPSHOT="$($SUDO cat -- "$LEGACY_UNIT" 2>/dev/null)" \
  || die "cannot read legacy unit"
if printf '%s\n' "$UNIT_SNAPSHOT" | grep -qE '^[[:space:]]*ExecStart=.*[[:space:]]+'; then
  die "unsupported legacy ExecStart arguments or drop-in layout"
fi

echo "migrate-production: baseline"
echo "  state=$STATE_LINE"
echo "  exec=$EXEC_LINE"
echo "  env=$ENV_LINE"
echo "  checkpoint=$CHECKPOINT_PATH"
echo "  running_digest=$RUNNING_DIGEST"

if [ "$MODE" = "preflight" ]; then
  echo "migrate-production: preflight-only; runtime unchanged"
  exit 0
fi

if [ "$MODE" = "dry-run" ]; then
  echo "migrate-production: dry-run; runtime unchanged"
  exit 0
fi

[ "${CONFIRM_PRODUCTION_MIGRATION:-0}" = 1 ] \
  || die "apply requires CONFIRM_PRODUCTION_MIGRATION=1"
printf 'Type MIGRATE to continue: '
read -r confirm
[ "$confirm" = "MIGRATE" ] || die "production migration cancelled"

command -v flock >/dev/null 2>&1 || die "flock is required"
command -v sha256sum >/dev/null 2>&1 || die "sha256sum is required"
command -v systemd-analyze >/dev/null 2>&1 || die "systemd-analyze is required"

$SUDO install -d -o root -g root -m 0755 "$NEW_DIR"
$SUDO install -d -o root -g root -m 0755 "$(dirname -- "$NEW_ENV")"
$SUDO install -d -o root -g root -m 0755 "$LOCK_DIR"
$SUDO touch "$LOCK_DIR/.production-migration.lock"
$SUDO chmod 0666 "$LOCK_DIR/.production-migration.lock"
exec 9>>"$LOCK_DIR/.production-migration.lock"
flock -n 9 || die "could not acquire production migration lock"

TMPFILES_RULE="d $LOCK_DIR 0755 root root -"
if $SUDO test -L "$TMPFILES_CONF"; then die "tmpfiles conf is a symlink"; fi
if $SUDO test -e "$TMPFILES_CONF"; then
  EXISTING="$($SUDO cat -- "$TMPFILES_CONF" 2>/dev/null)" || die "cannot read existing tmpfiles conf"
  [ "$EXISTING" = "$TMPFILES_RULE" ] || die "tmpfiles conf has unexpected content"
else
  TMPFILES_TMP="$($SUDO mktemp "$(dirname -- "$TMPFILES_CONF")/.snap-tmpfiles.XXXXXX")" \
    || die "could not create tmpfiles temp"
  printf '%s\n' "$TMPFILES_RULE" | $SUDO tee "$TMPFILES_TMP" >/dev/null
  if ! $SUDO ln -T -- "$TMPFILES_TMP" "$TMPFILES_CONF" 2>/dev/null; then
    $SUDO rm -f -- "$TMPFILES_TMP" 2>/dev/null || true
    die "could not publish tmpfiles conf"
  fi
  $SUDO rm -f -- "$TMPFILES_TMP" 2>/dev/null || true
fi
$SUDO systemd-tmpfiles --create "$TMPFILES_CONF" || die "systemd-tmpfiles failed"

ENV_TMP="$($SUDO mktemp "$(dirname -- "$NEW_ENV")/.snap-env.XXXXXX")" \
  || die "could not create EnvironmentFile temp"
SOURCE_PATHS="$(printf '%s\n' "$ENV_SNAPSHOT" | sed -n 's/^SOURCE_PATHS=//p' | head -1)"
GCL_PROJECT_ID="$(printf '%s\n' "$ENV_SNAPSHOT" | sed -n 's/^GCL_PROJECT_ID=//p' | head -1)"
STARTUP_POLICY="$(printf '%s\n' "$ENV_SNAPSHOT" | sed -n 's/^STARTUP_POLICY=//p' | head -1)"
GCL_RESOURCE_TYPE="$(printf '%s\n' "$ENV_SNAPSHOT" | sed -n 's/^GCL_RESOURCE_TYPE=//p' | head -1)"
GCL_BATCH_FLUSH_MS="$(printf '%s\n' "$ENV_SNAPSHOT" | sed -n 's/^GCL_BATCH_FLUSH_MS=//p' | head -1)"
POLL_INTERVAL_MS="$(printf '%s\n' "$ENV_SNAPSHOT" | sed -n 's/^POLL_INTERVAL_MS=//p' | head -1)"
RUST_LOG="$(printf '%s\n' "$ENV_SNAPSHOT" | sed -n 's/^RUST_LOG=//p' | head -1)"

if $SUDO test -e "$NEW_ENV"; then
  $SUDO rm -f -- "$ENV_TMP" 2>/dev/null || true
else
cat <<EOF | $SUDO tee "$ENV_TMP" >/dev/null
SINK_PROVIDER=gcp
SOURCE_PATHS=$SOURCE_PATHS
GCL_PROJECT_ID=$GCL_PROJECT_ID
GCL_LOG_NAME=titan-trader-diagnostics
CHECKPOINT_PATH=$CHECKPOINT_PATH
STARTUP_POLICY=$STARTUP_POLICY
EOF
  if [ -n "$GCL_RESOURCE_TYPE" ]; then printf 'GCL_RESOURCE_TYPE=%s\n' "$GCL_RESOURCE_TYPE" | $SUDO tee -a "$ENV_TMP" >/dev/null; fi
  if [ -n "$GCL_BATCH_FLUSH_MS" ]; then printf 'GCL_BATCH_FLUSH_MS=%s\n' "$GCL_BATCH_FLUSH_MS" | $SUDO tee -a "$ENV_TMP" >/dev/null; fi
  if [ -n "$POLL_INTERVAL_MS" ]; then printf 'POLL_INTERVAL_MS=%s\n' "$POLL_INTERVAL_MS" | $SUDO tee -a "$ENV_TMP" >/dev/null; fi
  if [ -n "$RUST_LOG" ]; then printf 'RUST_LOG=%s\n' "$RUST_LOG" | $SUDO tee -a "$ENV_TMP" >/dev/null; fi
  $SUDO chmod 0600 "$ENV_TMP"
  $SUDO ln -T -- "$ENV_TMP" "$NEW_ENV" 2>/dev/null || {
    $SUDO rm -f -- "$ENV_TMP" 2>/dev/null || true
    die "could not publish new EnvironmentFile"
  }
  $SUDO rm -f -- "$ENV_TMP" 2>/dev/null || true
fi

if ! $SUDO test -e "$NEW_BIN"; then
  BIN_TMP="$($SUDO mktemp "$NEW_DIR/.snap-bin.XXXXXX")" \
    || die "could not create executable temp"
  $SUDO cp -- "$LEGACY_BIN" "$BIN_TMP"
  $SUDO chmod 0755 "$BIN_TMP"
  SEED_DIGEST="$($SUDO sha256sum "$BIN_TMP" | awk '{print $1}')"
  [ "$SEED_DIGEST" = "$RUNNING_DIGEST" ] || {
    $SUDO rm -f -- "$BIN_TMP" 2>/dev/null || true
    die "seeded executable digest mismatch"
  }
  $SUDO mv -T -- "$BIN_TMP" "$NEW_BIN"
fi

UNIT_TMP="$($SUDO mktemp "$(dirname -- "$LEGACY_UNIT")/.snap-unit.XXXXXX.service")" \
  || die "could not create unit temp"
printf '%s\n' "$UNIT_SNAPSHOT" \
  | sed \
      -e "s|^ExecStart=.*|ExecStart=$NEW_BIN|" \
      -e "s|^EnvironmentFile=.*|EnvironmentFile=$NEW_ENV|" \
      -e "s|^KillSignal=.*|KillSignal=SIGINT|" \
      -e "s|^TimeoutStopSec=.*|TimeoutStopSec=45s|" \
  | $SUDO tee "$UNIT_TMP" >/dev/null
$SUDO chmod 0644 "$UNIT_TMP"
if command -v systemd-analyze >/dev/null 2>&1; then
  $SUDO systemd-analyze verify "$UNIT_TMP" >/dev/null 2>&1 \
    || {
      $SUDO rm -f -- "$UNIT_TMP" 2>/dev/null || true
      die "migrated unit validation failed"
    }
fi
$SUDO mv -T -- "$UNIT_TMP" "$LEGACY_UNIT"
$SUDO systemctl daemon-reload || die "systemctl daemon-reload failed"

echo "migrate-production: migration published"
echo "  env=$NEW_ENV"
echo "  binary=$NEW_BIN"
echo "  unit=$LEGACY_UNIT"
echo "  running_process_unchanged=yes"
