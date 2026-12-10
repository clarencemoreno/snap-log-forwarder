#!/usr/bin/env bash
# provision.sh — idempotent staging prerequisites for snap-log-forwarder.
#
# Runs ON the staging/builder VM as the deploy operator (needs passwordless
# sudo). Creates everything the deploy workflow requires, and NEVER clobbers:
#   - Rust toolchain (only if cargo is missing)
#   - /run/lock/snap-deploy  (fixed lock dir; installer refuses any other)
#   - INSTALL_DIR and the state dir (binary swap artifacts; checkpoints)
#   - EnvironmentFile skeleton (secrets are operator-supplied, never here)
#   - systemd unit (created only if absent; NOT started — the first deploy
#     installs the binary and starts it)
set -euo pipefail

INSTALL_DIR=${INSTALL_DIR:-/opt/snap-staging}
STATE_DIR=${STATE_DIR:-/var/lib/snap-staging}
SERVICE_NAME=${SERVICE_NAME:-snap-log-forwarder-staging}
BINARY_NAME=${BINARY_NAME:-snap-log-forwarder}
ENV_FILE=${ENV_FILE:-/etc/default/${SERVICE_NAME}}
UNIT=${UNIT:-/etc/systemd/system/${SERVICE_NAME}.service}
LOCK_DIR=${LOCK_DIR:-/run/lock/snap-deploy}
SUDO=${SUDO:-sudo -n}
# Explicit GCP project id for the staging sink contract. Required: there is
# no silent default, because provisioning the wrong project is unrecoverable
# by idempotence (the EnvironmentFile is created once, never clobbered).
GCL_PROJECT_ID=${GCL_PROJECT_ID:-}

say() { printf 'provision: %s\n' "$*"; }
fail() { printf 'provision: %s\n' "$*" >&2; exit 1; }

for t in curl systemctl install stat id tee; do
  command -v "$t" >/dev/null 2>&1 || fail "required tool missing: $t"
done
$SUDO true 2>/dev/null || fail "passwordless sudo required ('sudo -n' failed); configure sudoers first"

RUN_USER="$(id -un)"
RUN_GROUP="$(id -gn)"

# 0. Validate the explicit GCL_PROJECT_ID BEFORE any mutation (nothing below
#    this point runs if the project id is missing or malformed).
if [ -z "$GCL_PROJECT_ID" ]; then
  fail "GCL_PROJECT_ID is required (explicit, no default); re-run as: GCL_PROJECT_ID=<project> $0"
fi
case "$GCL_PROJECT_ID" in
  *[!a-z0-9-]*|"" ) fail "GCL_PROJECT_ID '$GCL_PROJECT_ID' is not a valid GCP project id (lowercase letters, digits, hyphens)" ;;
esac
[ "$(printf '%s' "$GCL_PROJECT_ID" | wc -c | tr -d ' ')" -ge 6 ] \
  || fail "GCL_PROJECT_ID is too short to be a real project id"

# 1. Rust toolchain — only when missing.
if command -v cargo >/dev/null 2>&1; then
  say "cargo already present: $(cargo --version 2>/dev/null || true)"
else
  [ -x "$HOME/.cargo/bin/cargo" ] || {
    say "installing rustup (minimal, stable) ..."
    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain stable >/dev/null
  }
  export PATH="$HOME/.cargo/bin:$PATH"
  command -v cargo >/dev/null 2>&1 || fail "cargo still missing after rustup install"
  say "toolchain ready: $(cargo --version)"
fi

# 2. Fixed lock dir — root-owned, exactly as install.sh requires.
$SUDO install -d -o root -g root -m 0755 "$LOCK_DIR"

# 3. Staging install dir (root-owned; installer writes via sudo) and state
#    dirs owned by the deploy user (watched input + checkpoint).
$SUDO install -d -o root -g root -m 0755 "$INSTALL_DIR"
$SUDO install -d -o "$RUN_USER" -g "$RUN_GROUP" -m 0755 "$STATE_DIR"
$SUDO install -d -o "$RUN_USER" -g "$RUN_GROUP" -m 0755 "$STATE_DIR/incoming"

# 4. EnvironmentFile — GCP sink contract; created once, never overwritten.
#    A new file is written to a root-owned 0600 temp file BESIDE the
#    destination, validated, then published by atomic rename — never
#    replacing an existing file. An existing file is parsed as DATA (grep on
#    KEY= lines; it is never sourced/executed), must contain all six staging
#    settings, and must contain no legacy sink keys. On mismatch only the key
#    NAMES needing repair are printed (never values); the file and services
#    are untouched.
STAGE_KEYS="SINK_PROVIDER SOURCE_PATHS GCL_PROJECT_ID GCL_LOG_NAME CHECKPOINT_PATH STARTUP_POLICY"
LEGACY_KEYS="CLOUD_LOG_API_URL CLOUD_LOG_API_KEY WATCH_FILE_PATH RUST_LOG_JSON_PATH"
ENV_TMP=""
trap '[ -n "$ENV_TMP" ] && rm -f "$ENV_TMP" 2>/dev/null || true' EXIT

if [ ! -e "$ENV_FILE" ]; then
  ENV_TMP="${ENV_FILE}.tmp.$$"
  cat > "$ENV_TMP" <<EOF
# ${SERVICE_NAME} staging configuration (provisioned skeleton).
# GCP sink contract — authenticates via the GCE metadata server (instance
# identity). Do not add CLOUD_LOG_API_URL, CLOUD_LOG_API_KEY, or any secret.
SINK_PROVIDER=gcp
SOURCE_PATHS=${STATE_DIR}/incoming/app.jsonl
GCL_PROJECT_ID=${GCL_PROJECT_ID}
GCL_LOG_NAME=${SERVICE_NAME}
CHECKPOINT_PATH=${STATE_DIR}/checkpoints.json
STARTUP_POLICY=backfill
EOF
  $SUDO chown root:root "$ENV_TMP"
  $SUDO chmod 0600 "$ENV_TMP"
  # Validate the six contract settings in the temp file before publishing.
  for k in $STAGE_KEYS; do
    grep -q "^${k}=." "$ENV_TMP" || { rm -f "$ENV_TMP"; ENV_TMP=""; fail "internal: temp env file lacks ${k}"; }
  done
  grep -q '^SINK_PROVIDER=gcp$' "$ENV_TMP" || { rm -f "$ENV_TMP"; ENV_TMP=""; fail "internal: temp env file SINK_PROVIDER is not gcp"; }
  # Publish atomically; refuse to replace anything that appeared meanwhile.
  [ ! -e "$ENV_FILE" ] || { rm -f "$ENV_TMP"; ENV_TMP=""; fail "$ENV_FILE appeared during provisioning — not replacing it"; }
  $SUDO mv "$ENV_TMP" "$ENV_FILE"
  ENV_TMP=""
  say "created env file $ENV_FILE (GCP sink contract; source file created on first write)"
else
  missing=""; legacy=""; badval=""
  for k in $STAGE_KEYS; do
    if ! grep -q "^${k}=." "$ENV_FILE"; then missing="$missing $k"; fi
  done
  for k in $LEGACY_KEYS; do
    if grep -q "^${k}=" "$ENV_FILE"; then legacy="$legacy $k"; fi
  done
  if ! grep -q '^SINK_PROVIDER=gcp$' "$ENV_FILE"; then badval="$badval SINK_PROVIDER"; fi
  if [ -n "$missing$legacy$badval" ]; then
    say "env file $ENV_FILE needs repair — missing:${missing:- none}" >&2
    say "legacy keys present:${legacy:- none}" >&2
    say "wrong values:${badval:- none}" >&2
    fail "env file preserved untouched; repair the listed keys (values are not printed), then re-run"
  fi
  say "env file already present and conforms to the contract (left untouched)"
fi

# 5. systemd unit — created only if absent, never started here. ExecStart
#    must match INSTALL_DIR/BINARY_NAME (install.sh validates this).
if [ ! -f "$UNIT" ]; then
  cat <<EOF | $SUDO tee "$UNIT" >/dev/null
[Unit]
Description=snap-log-forwarder staging service
After=network-online.target

[Service]
Type=simple
User=$RUN_USER
Group=$RUN_GROUP
EnvironmentFile=$ENV_FILE
ExecStart=$INSTALL_DIR/$BINARY_NAME
Restart=on-failure
RestartSec=5s
KillSignal=SIGINT
TimeoutStopSec=45s

[Install]
WantedBy=multi-user.target
EOF
  $SUDO systemctl daemon-reload
  say "created unit $UNIT (NOT started; first deploy installs the binary and starts it)"
else
  say "unit already present: $UNIT (left untouched)"
fi

# 6. Verify installer-critical invariants.
[ -d "$LOCK_DIR" ] || fail "$LOCK_DIR missing"
[ "$($SUDO stat -c %u "$LOCK_DIR")" = 0 ] || fail "$LOCK_DIR is not root-owned"
[ -d "$INSTALL_DIR" ] || fail "INSTALL_DIR $INSTALL_DIR missing"
[ -x "$UNIT" ] || true
grep -q "^ExecStart=$INSTALL_DIR/$BINARY_NAME$" "$UNIT" \
  || fail "unit ExecStart does not match $INSTALL_DIR/$BINARY_NAME"
grep -q '^KillSignal=SIGINT$' "$UNIT" || fail "unit KillSignal is not SIGINT"

say "done. Next: configure the GCP Logging sink and JSONL sources in $ENV_FILE, then run the staging deploy."
