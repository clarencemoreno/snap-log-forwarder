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

# 0b. Validate an EXISTING EnvironmentFile as data BEFORE any directory or
#     service mutation. Duplicate/conflicting assignments, missing settings,
#     legacy sink keys, a non-gcp SINK_PROVIDER, or a project id that differs
#     from the requested one are all rejected. Only key NAMES needing repair
#     are printed (never values); the file is never sourced or modified.
STAGE_KEYS="SINK_PROVIDER SOURCE_PATHS GCL_PROJECT_ID GCL_LOG_NAME CHECKPOINT_PATH STARTUP_POLICY"
LEGACY_KEYS="CLOUD_LOG_API_URL CLOUD_LOG_API_KEY WATCH_FILE_PATH RUST_LOG_JSON_PATH"

validate_env_file() { # $1 = path; parses as data, prints key names only
  f="$1"; missing=""; legacy=""; dup=""; badval=""; n=""; existing_proj=""
  for k in $STAGE_KEYS; do
    if ! grep -q "^${k}=." "$f"; then missing="$missing $k"; fi
    n=$(grep -c "^${k}=" "$f" 2>/dev/null || true)
    if [ "${n:-0}" -gt 1 ]; then dup="$dup $k"; fi
  done
  for k in $LEGACY_KEYS; do
    if grep -q "^${k}=" "$f"; then legacy="$legacy $k"; fi
    n=$(grep -c "^${k}=" "$f" 2>/dev/null || true)
    if [ "${n:-0}" -gt 1 ]; then dup="$dup $k"; fi
  done
  if ! grep -q '^SINK_PROVIDER=gcp$' "$f"; then badval="$badval SINK_PROVIDER"; fi
  existing_proj=$(grep "^GCL_PROJECT_ID=" "$f" | head -1 | cut -d= -f2- || true)
  if [ -n "$existing_proj" ] && [ "$existing_proj" != "$GCL_PROJECT_ID" ]; then
    badval="$badval GCL_PROJECT_ID"
  fi
  [ -z "$missing$legacy$dup$badval" ] && return 0
  [ -n "$missing" ] && say "missing:${missing}" >&2
  [ -n "$legacy" ]  && say "legacy keys present:${legacy}" >&2
  [ -n "$dup" ]     && say "duplicate/conflicting:${dup}" >&2
  [ -n "$badval" ]  && say "wrong or conflicting values:${badval}" >&2
  return 1
}

ENV_EXISTS=0
if [ -e "$ENV_FILE" ]; then
  ENV_EXISTS=1
  if ! validate_env_file "$ENV_FILE"; then
    fail "env file $ENV_FILE needs repair (key names above; values not printed) — file and services untouched"
  fi
  say "env file $ENV_FILE already present and conforms to the contract (left untouched)"
fi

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
#    All I/O on the destination path is PRIVILEGED: the temp file is created
#    root-owned 0600 by the sudo'd writer (umask 077), validated through a
#    privileged read, and published with a same-directory hard link (`ln`
#    fails with EEXIST when the destination already exists — an atomic
#    no-replace primitive, so a check-then-mv race cannot replace a
#    concurrent writer). The file is never sourced; validation parses
#    assignments as data.
ENV_TMP=""
trap '[ -n "$ENV_TMP" ] && $SUDO rm -f "$ENV_TMP" 2>/dev/null || true' EXIT

if [ "$ENV_EXISTS" = 0 ]; then
  [ -d "$(dirname "$ENV_FILE")" ] || fail "destination directory $(dirname "$ENV_FILE") does not exist"
  ENV_TMP="${ENV_FILE}.tmp.$$"
  cat <<EOF | $SUDO sh -c 'umask 077; exec cat > "$1"' sh "$ENV_TMP"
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
  # Validate through a privileged read (the temp is root-owned 0600).
  for k in $STAGE_KEYS; do
    $SUDO grep -q "^${k}=." "$ENV_TMP" || { $SUDO rm -f "$ENV_TMP" 2>/dev/null || true; ENV_TMP=""; fail "internal: temp env file lacks ${k}"; }
  done
  $SUDO grep -q '^SINK_PROVIDER=gcp$' "$ENV_TMP" || { $SUDO rm -f "$ENV_TMP" 2>/dev/null || true; ENV_TMP=""; fail "internal: temp env file SINK_PROVIDER is not gcp"; }
  # Publish atomically WITHOUT replacing: ln fails if the destination exists.
  if ! $SUDO ln "$ENV_TMP" "$ENV_FILE" 2>/dev/null; then
    $SUDO rm -f "$ENV_TMP" 2>/dev/null || true; ENV_TMP=""
    fail "concurrent writer published $ENV_FILE first — not replacing it; re-run to validate the existing file"
  fi
  $SUDO rm -f "$ENV_TMP" 2>/dev/null || true; ENV_TMP=""
  say "created env file $ENV_FILE (GCP sink contract; source file created on first write)"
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
