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
UNIT=/etc/systemd/system/${SERVICE_NAME}.service
SUDO=${SUDO:-sudo -n}

say() { printf 'provision: %s\n' "$*"; }
fail() { printf 'provision: %s\n' "$*" >&2; exit 1; }

for t in curl systemctl install stat id tee; do
  command -v "$t" >/dev/null 2>&1 || fail "required tool missing: $t"
done
$SUDO true 2>/dev/null || fail "passwordless sudo required ('sudo -n' failed); configure sudoers first"

RUN_USER="$(id -un)"
RUN_GROUP="$(id -gn)"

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
$SUDO install -d -o root -g root -m 0755 /run/lock/snap-deploy

# 3. Staging install dir (root-owned; installer writes via sudo) and state
#    dirs owned by the deploy user (watched input + checkpoint).
$SUDO install -d -o root -g root -m 0755 "$INSTALL_DIR"
$SUDO install -d -o "$RUN_USER" -g "$RUN_GROUP" -m 0755 "$STATE_DIR"
$SUDO install -d -o "$RUN_USER" -g "$RUN_GROUP" -m 0755 "$STATE_DIR/incoming"

# 4. EnvironmentFile skeleton — created once, never overwritten. Secrets are
#    operator-supplied; staging must NOT point at a production log stream.
if [ ! -f "$ENV_FILE" ]; then
  cat <<EOF | $SUDO tee "$ENV_FILE" >/dev/null
# ${SERVICE_NAME} staging configuration (provisioned skeleton).
# Fill in CLOUD_LOG_API_URL / CLOUD_LOG_API_KEY for a STAGING log
# destination before the first deploy. Never point staging at a
# production stream.
WATCH_FILE_PATH=${STATE_DIR}/incoming
RUST_LOG_JSON_PATH=${STATE_DIR}/checkpoint.json
DEBOUNCE_MS=500
MAX_RETRIES=3
CLOUD_LOG_API_URL=
CLOUD_LOG_API_KEY=
EOF
  $SUDO chown root:root "$ENV_FILE"
  $SUDO chmod 0600 "$ENV_FILE"
  say "created env skeleton $ENV_FILE (EDIT IT: staging log destination + API key)"
else
  say "env file already present: $ENV_FILE (left untouched)"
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
[ -d /run/lock/snap-deploy ] || fail "/run/lock/snap-deploy missing"
[ "$($SUDO stat -c %u /run/lock/snap-deploy)" = 0 ] || fail "/run/lock/snap-deploy is not root-owned"
[ -d "$INSTALL_DIR" ] || fail "INSTALL_DIR $INSTALL_DIR missing"
[ -x "$UNIT" ] || true
grep -q "^ExecStart=$INSTALL_DIR/$BINARY_NAME$" "$UNIT" \
  || fail "unit ExecStart does not match $INSTALL_DIR/$BINARY_NAME"
grep -q '^KillSignal=SIGINT$' "$UNIT" || fail "unit KillSignal is not SIGINT"

say "done. Next: fill in $ENV_FILE, then run the staging deploy."