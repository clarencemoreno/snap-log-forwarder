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
TMPFILES_CONF=${TMPFILES_CONF:-/etc/tmpfiles.d/snap-deploy.conf}
SUDO=${SUDO:-sudo -n}
# Explicit GCP project id for the staging sink contract. Required: there is
# no silent default, because provisioning the wrong project is unrecoverable
# by idempotence (the EnvironmentFile is created once, never clobbered).
GCL_PROJECT_ID=${GCL_PROJECT_ID:-}

say() { printf 'provision: %s\n' "$*"; }
fail() { printf 'provision: %s\n' "$*" >&2; exit 1; }

for t in curl systemctl install stat id tee systemd-tmpfiles; do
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

# 0b. Validate the EnvironmentFile destination BEFORE any directory or
#     service mutation. A directory or symlink destination is refused. An
#     existing file is read ONCE with a privileged snapshot (sudo cat) and
#     every check runs against that snapshot parsed as data (never sourced):
#     required keys, uniqueness, allowed keys, legacy sink keys, non-gcp
#     SINK_PROVIDER, and a project differing from the requested one. Only key
#     NAMES needing repair are printed (never values).
STAGE_KEYS="SINK_PROVIDER SOURCE_PATHS GCL_PROJECT_ID GCL_LOG_NAME CHECKPOINT_PATH STARTUP_POLICY"
LEGACY_KEYS="CLOUD_LOG_API_URL CLOUD_LOG_API_KEY WATCH_FILE_PATH RUST_LOG_JSON_PATH"
ENV_SNAPSHOT=""

# The EnvironmentFile parent directory must exist before any mutation;
# provisioning never creates it (it is part of the VM image layout).
DEST_DIR="$(dirname "$ENV_FILE")"
[ -d "$DEST_DIR" ] || fail "destination directory $DEST_DIR does not exist"
if [ -d "$ENV_FILE" ]; then fail "env destination $ENV_FILE is a directory — refusing"; fi
if [ -L "$ENV_FILE" ]; then fail "env destination $ENV_FILE is a symlink — refusing"; fi
# A symlinked unit path is refused up front: `[ ! -f "$UNIT" ]` follows
# symlinks and `tee` would write through a dangling symlink.
if [ -L "$UNIT" ]; then fail "unit destination $UNIT is a symlink — refusing; never following symlinks"; fi

read_env_snapshot() { # $1 = path → ENV_SNAPSHOT; nonzero if unreadable
  local snap
  if ! snap="$($SUDO cat -- "$1" 2>/dev/null)"; then ENV_SNAPSHOT=""; return 1; fi
  ENV_SNAPSHOT="$snap"
  return 0
}

validate_snapshot() { # validates $ENV_SNAPSHOT as data; prints key names/line numbers only
  missing=""; legacy=""; dup=""; badval=""; unknown=""; malformed=""; n=""; k=""; v=""; line=""
  # Strict canonical EnvironmentFile subset, parsed as data (never sourced):
  # blank lines, column-0 comments, and canonical KEY=VALUE assignments only.
  # An assignment is canonical when the key matches [A-Za-z_][A-Za-z0-9_]*
  # with NO whitespace anywhere around '=' and the value is non-empty with no
  # whitespace at all. Anything else — indented assignments, 'KEY = value',
  # quoted values, trailing-space variants — is a malformed data error,
  # reported by line number; line content (possibly a conflicting secret)
  # is never printed.
  local ln_no=0
  while IFS= read -r line; do
    ln_no=$((ln_no + 1))
    case "$line" in
      "") continue ;;
      \#*) continue ;;
    esac
    if ! printf '%s\n' "$line" | grep -qE '^[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]+$'; then
      malformed="$malformed line$ln_no"
      continue
    fi
    k="${line%%=*}"; v="${line#*=}"
    case " $STAGE_KEYS " in
      *" $k "*)
        n=$(printf '%s\n' "$ENV_SNAPSHOT" | grep -c "^${k}=" || true)
        if [ "${n:-0}" -gt 1 ]; then dup="$dup $k"; fi
        # Value contract: only SINK_PROVIDER and GCL_PROJECT_ID are pinned.
        # SOURCE_PATHS, GCL_LOG_NAME, CHECKPOINT_PATH, and STARTUP_POLICY are
        # operator-editable — presence and canonical form only — because the
        # EnvironmentFile is an operator-owned skeleton after creation (see
        # the "Next:" guidance at the end of this script). Pinning them
        # would make legitimate operator customization fail on every re-run.
        case "$k" in
          SINK_PROVIDER) [ "$v" = "gcp" ] || badval="$badval $k" ;;
          GCL_PROJECT_ID) [ "$v" = "$GCL_PROJECT_ID" ] || badval="$badval $k" ;;
        esac
        ;;
      *)
        # Allowed-keys check: anything outside the six contract keys and the
        # named legacy keys is rejected (names only).
        case " $LEGACY_KEYS " in
          *" $k "*) legacy="$legacy $k" ;;
          *) unknown="$unknown $k" ;;
        esac
        n=$(printf '%s\n' "$ENV_SNAPSHOT" | grep -c "^${k}=" || true)
        if [ "${n:-0}" -gt 1 ]; then dup="$dup $k"; fi
        ;;
    esac
  done <<< "$ENV_SNAPSHOT"
  for k in $STAGE_KEYS; do
    if ! printf '%s\n' "$ENV_SNAPSHOT" | grep -q "^${k}=[^[:space:]]"; then missing="$missing $k"; fi
  done
  [ -z "$missing$legacy$dup$badval$unknown$malformed" ] && return 0
  [ -n "$missing" ]    && say "missing:${missing}" >&2
  [ -n "$legacy" ]     && say "legacy keys present:${legacy}" >&2
  [ -n "$dup" ]        && say "duplicate/conflicting:${dup}" >&2
  [ -n "$badval" ]     && say "wrong or conflicting values:${badval}" >&2
  [ -n "$unknown" ]    && say "unknown keys present:${unknown}" >&2
  [ -n "$malformed" ]  && say "non-canonical lines (indented/whitespace-variant assignments refused):${malformed}" >&2
  return 1
}

ENV_EXISTS=0
if [ -e "$ENV_FILE" ]; then
  ENV_EXISTS=1
  if ! read_env_snapshot "$ENV_FILE"; then
    fail "cannot read $ENV_FILE with privileged cat — file and services untouched (fix ownership/mode, then re-run)"
  fi
  if ! validate_snapshot; then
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

# 2. Fixed lock dir — root-owned, exactly as install.sh requires. /run is
#    volatile, so also provision a tmpfiles rule that recreates the lock
#    dir on every boot, and apply it for the current boot.
$SUDO install -d -o root -g root -m 0755 "$LOCK_DIR"
# Recreate the lock dir on boot via tmpfiles.d. Never clobber an
# existing conf: adopt it only if it is a regular, non-symlink file
# whose single line is exactly the expected rule; otherwise refuse
# and leave it untouched. New files are published with privileged
# mktemp + ln -T (no plain-ln fallback, which could follow a symlink).
TMPFILES_RULE="d $LOCK_DIR 0755 root root -"
if [ -L "$TMPFILES_CONF" ]; then
  fail "tmpfiles conf $TMPFILES_CONF is a symlink — refusing; never following symlinks"
fi
if [ -e "$TMPFILES_CONF" ]; then
  if [ ! -f "$TMPFILES_CONF" ]; then
    fail "tmpfiles conf $TMPFILES_CONF exists but is not a regular file — refusing; inspect before retrying"
  fi
  if ! TMPFILES_EXISTING="$($SUDO cat -- "$TMPFILES_CONF" 2>/dev/null)"; then
    fail "cannot read tmpfiles conf $TMPFILES_CONF with privileged cat — file untouched (fix ownership/mode, then re-run)"
  fi
  if [ "$TMPFILES_EXISTING" != "$TMPFILES_RULE" ]; then
    fail "tmpfiles conf $TMPFILES_CONF exists with different content — refusing to clobber; inspect before retrying"
  fi
  say "tmpfiles conf $TMPFILES_CONF already present with the expected rule (left untouched)"
else
  TMPFILES_TMP="$($SUDO mktemp "$(dirname -- "$TMPFILES_CONF")/.snap-tmpfiles.XXXXXX")" \
    || fail "privileged mktemp in $(dirname -- "$TMPFILES_CONF") failed"
  printf '%s\n' "$TMPFILES_RULE" | $SUDO tee "$TMPFILES_TMP" >/dev/null
  if $SUDO ln -T -- "$TMPFILES_TMP" "$TMPFILES_CONF" 2>/dev/null; then
    $SUDO rm -f -- "$TMPFILES_TMP" 2>/dev/null || true
  else
    $SUDO rm -f -- "$TMPFILES_TMP" 2>/dev/null || true
    # Publication lost a race: adopt only an exact, regular, non-symlink winner.
    if [ ! -L "$TMPFILES_CONF" ] && [ -f "$TMPFILES_CONF" ] \
       && [ "$($SUDO cat -- "$TMPFILES_CONF" 2>/dev/null || true)" = "$TMPFILES_RULE" ]; then
      say "concurrent creator published the expected tmpfiles rule — adopted; not clobbering"
    else
      fail "concurrent publish raced and $TMPFILES_CONF is not the expected rule — refusing; inspect before retrying"
    fi
  fi
fi
$SUDO systemd-tmpfiles --create "$TMPFILES_CONF" \
  || fail "systemd-tmpfiles --create $TMPFILES_CONF failed"
[ -d "$LOCK_DIR" ] || fail "$LOCK_DIR missing after tmpfiles creation"

# 3. Staging install dir (root-owned; installer writes via sudo) and state
#    dirs owned by the deploy user (watched input + checkpoint).
$SUDO install -d -o root -g root -m 0755 "$INSTALL_DIR"
$SUDO install -d -o "$RUN_USER" -g "$RUN_GROUP" -m 0755 "$STATE_DIR"
$SUDO install -d -o "$RUN_USER" -g "$RUN_GROUP" -m 0755 "$STATE_DIR/incoming"

# 4. EnvironmentFile — GCP sink contract; created once, never overwritten.
#    All I/O on the destination path is PRIVILEGED: a unique temp file is
#    created with privileged mktemp (mode 0600 from creation) in the
#    destination directory, filled via privileged tee, validated from a
#    single privileged snapshot, and published with a same-directory
#    'ln -T --' hard link (Debian/Linux target; NO plain-ln fallback, which
#    could follow a symlink or write inside a directory) that refuses to
#    replace an existing destination (no check-then-mv race). If publication
#    loses a race, the winner is confirmed by an lstat-class check (regular,
#    non-symlink) and re-read with privileged I/O; it is ADOPTED only when
#    that check and its parsed-settings validation both pass — never clobbered.
#    The file is never sourced; validation parses a strict canonical subset.
ENV_TMP=""
trap '[ -n "$ENV_TMP" ] && $SUDO rm -f -- "$ENV_TMP" 2>/dev/null || true' EXIT

publish_no_clobber() { # $1 tmp, $2 dest → 0 published; nonzero if dest exists
  # Debian/Linux target only: GNU ln -T treats the destination as a plain
  # file and fails if ANYTHING (file, symlink, or directory) already exists
  # there. There is deliberately NO plain-ln fallback: falling back could
  # follow a symlink at the destination or write inside a directory.
  $SUDO ln -T -- "$1" "$2" 2>/dev/null
}

if [ "$ENV_EXISTS" = 0 ]; then
  # Privileged mktemp: unique name, mode 0600 from creation, same directory.
  ENV_TMP="$($SUDO mktemp "$DEST_DIR/.snap-env.XXXXXX")" \
    || fail "privileged mktemp in $DEST_DIR failed"
  cat <<EOF | $SUDO tee "$ENV_TMP" >/dev/null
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
  # Validate through a single privileged snapshot of the temp file.
  if ! read_env_snapshot "$ENV_TMP" || ! validate_snapshot; then
    $SUDO rm -f -- "$ENV_TMP" 2>/dev/null || true; ENV_TMP=""
    fail "internal: generated temp env file violates the contract (key names above)"
  fi
  if publish_no_clobber "$ENV_TMP" "$ENV_FILE"; then
    $SUDO rm -f -- "$ENV_TMP" 2>/dev/null || true; ENV_TMP=""
    say "created env file $ENV_FILE (GCP sink contract; source file created on first write)"
  else
    # Publication lost a race: something now exists at the destination. Confirm
    # the winner with lstat-class checks (-L/-d do not follow symlinks), then
    # re-read it with privileged I/O and adopt ONLY if it is a regular,
    # non-symlink file whose parsed settings validate. Never follow a symlink,
    # never write inside a directory, never clobber.
    $SUDO rm -f -- "$ENV_TMP" 2>/dev/null || true; ENV_TMP=""
    if [ -L "$ENV_FILE" ]; then
      fail "concurrent publish raced and $ENV_FILE is now a symlink — refusing; never following symlinks"
    fi
    if [ -d "$ENV_FILE" ]; then
      fail "concurrent publish raced and $ENV_FILE is now a directory — refusing; never writing into directories"
    fi
    if [ ! -f "$ENV_FILE" ]; then
      fail "concurrent publish raced and $ENV_FILE is now a non-regular file — refusing to adopt"
    fi
    if ! read_env_snapshot "$ENV_FILE"; then
      fail "concurrent publish raced and $ENV_FILE is now unreadable — inspect before retrying"
    fi
    if ! validate_snapshot; then
      fail "concurrent winner's env file is invalid (key names above) — file preserved, not clobbered"
    fi
    say "concurrent creator published a conforming regular file $ENV_FILE — adopted; not clobbering"
  fi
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
grep -q "^ExecStart=$INSTALL_DIR/$BINARY_NAME$" "$UNIT" \
  || fail "unit ExecStart does not match $INSTALL_DIR/$BINARY_NAME"
grep -q '^KillSignal=SIGINT$' "$UNIT" || fail "unit KillSignal is not SIGINT"

say "done. Next: configure the GCP Logging sink and JSONL sources in $ENV_FILE, then run the staging deploy."
