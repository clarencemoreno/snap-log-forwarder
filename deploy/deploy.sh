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
#                        (The install lock is managed entirely by install.sh
#                        in a fixed, administrator-owned directory keyed by the
#                        canonical live path; deploy.sh cannot redirect it.)
#   REPO_DIR             repo to deploy from            (default: repo containing this script)
#   SERVICE_NAME         systemd service name           (default: snap-log-forwarder)
#   INSTALL_DIR          install dir on runtime VM      (default: /opt/snap)
#   BINARY_NAME          binary name                    (default: snap-log-forwarder)
#   DRAIN_TIMEOUT_SECS   drain timeout for stop         (default: 30)
#   HEALTH_CHECK_SECS    max wait for health check      (default: 15)
#   HEALTH_CHECK_CMD     health check shell command     (default: systemctl is-active)
#   DEPLOY_LOG           audit log path                 (default: $REPO_DIR/deploy.log)
#   PREBUILT_BIN         opt-in: path to a prebuilt target-architecture
#                        artifact. When set, the local build is skipped (logged
#                        loudly) and this file is used after manifest + ELF +
#                        digest verification. Default: empty = local build.
#   PREBUILT_MANIFEST    required with PREBUILT_BIN: KEY=VALUE trusted build
#                        manifest binding the full merged SHA to the artifact
#                        SHA-256 and the Linux x86-64 architecture (producer:
#                        deploy/make-build-manifest.sh on the builder).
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
PREBUILT_BIN="${PREBUILT_BIN:-}"
PREBUILT_MANIFEST="${PREBUILT_MANIFEST:-}"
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
#
# gcp_iap never uses `gcloud compute ssh`/`gcloud compute scp`: both publish
# the caller's public key into project metadata when one is not already
# present, mutating the project on every deploy. Instead, open an IAP tunnel
# with `gcloud compute start-iap-tunnel` and use plain ssh/scp with a
# pre-authorized key (SNAP_SSH_KEY_FILE, resolved in the gcp_iap
# preconditions: explicit export, else ~/.ssh/google_compute_engine,
# then ~/.ssh/id_ed25519).
# IdentitiesOnly + BatchMode refuse any other key or prompt.
iap_tunnel_start() {
  local key_file port tries
  key_file="$SNAP_SSH_KEY_FILE"
  [ -r "$key_file" ] || die "gcp_iap requires a pre-authorized SSH key at $key_file (set SNAP_SSH_KEY_FILE); refusing to let gcloud publish a key"
  port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')" \
    || die "could not allocate a local port for the IAP tunnel"
  gcloud compute start-iap-tunnel "$TRADER_HOST" 22 \
    --project="$GCP_PROJECT" --zone="$GCP_ZONE" \
    --local-host-port="127.0.0.1:$port" &
  IAP_TUNNEL_PID=$!
  IAP_PORT="$port"
  tries=0
  while [ "$tries" -lt 40 ]; do
    if python3 -c "import socket, sys; s = socket.socket(); s.settimeout(1); sys.exit(0 if s.connect_ex(('127.0.0.1', $port)) == 0 else 1)" 2>/dev/null; then
      break
    fi
    tries=$((tries + 1))
    sleep 0.25
  done
  if [ "$tries" -ge 40 ]; then
    kill "$IAP_TUNNEL_PID" 2>/dev/null || true
    wait "$IAP_TUNNEL_PID" 2>/dev/null || true
    die "IAP tunnel to $TRADER_HOST did not become ready"
  fi
  IAP_SSH_USER="${SNAP_SSH_USER:-}"
  [ -n "$IAP_SSH_USER" ] || { kill "$IAP_TUNNEL_PID" 2>/dev/null || true; wait "$IAP_TUNNEL_PID" 2>/dev/null || true; die "SNAP_SSH_USER is required for gcp_iap transport (OS Login usernames are not the email prefix); refusing to guess"; }
  IAP_HOST_KEY_ALIAS="$GCP_PROJECT-$GCP_ZONE-$TRADER_HOST"
  IAP_KEY_FILE="$key_file"
}

iap_tunnel_stop() {
  kill "$IAP_TUNNEL_PID" 2>/dev/null || true
  wait "$IAP_TUNNEL_PID" 2>/dev/null || true
}

# remote_run <script> [args...]: script is fed on stdin to `bash -s --`
# on the remote host; args cross the boundary only via printf %q, so
# values with spaces, quotes, $(), or backticks are data, never
# remote-shell syntax. Exit status is the remote script's, preserved
# across tunnel teardown. Never interpolate values into the script.
remote_run() {
  local script remote_cmd arg rc
  script="$1"; shift
  remote_cmd="bash -s --"
  for arg in "$@"; do remote_cmd+=" $(printf '%q' "$arg")"; done
  case "$SSH_TRANSPORT" in
    ssh)     printf '%s\n' "$script" | ssh "$TRADER_HOST" "$remote_cmd" ;;
    gcp_iap)
      iap_tunnel_start
      printf '%s\n' "$script" | ssh -i "$IAP_KEY_FILE" -o IdentitiesOnly=yes -o BatchMode=yes \
        -o StrictHostKeyChecking=accept-new \
        -o HostKeyAlias="$IAP_HOST_KEY_ALIAS" \
        -p "$IAP_PORT" "$IAP_SSH_USER@127.0.0.1" "$remote_cmd"
      rc=$?
      iap_tunnel_stop
      return "$rc" ;;
    *) die "unknown SSH_TRANSPORT: $SSH_TRANSPORT (expected ssh|gcp_iap)" ;;
  esac
}

remote_copy() {
  case "$SSH_TRANSPORT" in
    ssh)     scp -q "$1" "$TRADER_HOST:$2" ;;
    gcp_iap)
      iap_tunnel_start
      scp -q -i "$IAP_KEY_FILE" -o IdentitiesOnly=yes -o BatchMode=yes \
        -o StrictHostKeyChecking=accept-new \
        -o HostKeyAlias="$IAP_HOST_KEY_ALIAS" \
        -P "$IAP_PORT" \
        "$1" "$IAP_SSH_USER@127.0.0.1:$2"
      local rc=$?
      iap_tunnel_stop
      return "$rc" ;;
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
    command -v python3 >/dev/null 2>&1 || die "python3 not found on this machine (needed for IAP tunnel port allocation)"
    # Resolve the pre-authorized key: explicit export wins; otherwise
    # prefer the Cloud Shell key, then id_ed25519.
    if [ -n "${SNAP_SSH_KEY_FILE:-}" ]; then
      [ -r "$SNAP_SSH_KEY_FILE" ] || die "SNAP_SSH_KEY_FILE=$SNAP_SSH_KEY_FILE is not readable (set SNAP_SSH_KEY_FILE); refusing to let gcloud publish a key"
    else
      for _key in "$HOME/.ssh/google_compute_engine" "$HOME/.ssh/id_ed25519"; do
        if [ -r "$_key" ]; then SNAP_SSH_KEY_FILE="$_key"; break; fi
      done
      [ -n "${SNAP_SSH_KEY_FILE:-}" ] || die "no readable pre-authorized SSH key; checked \$HOME/.ssh/google_compute_engine and \$HOME/.ssh/id_ed25519 (set SNAP_SSH_KEY_FILE); refusing to let gcloud publish a key"
    fi
    export SNAP_SSH_KEY_FILE
    unset _key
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

# ---- artifact selection: local build (default) or verified prebuilt ----
# ELF header type gate: parse the header bytes directly (od, portable).
# Accepts ELF64 x86-64 ET_EXEC; accepts ET_DYN only with a PT_INTERP program
# header (PIE executable); rejects ET_REL and interpreter-less ET_DYN.
elf_le() { # elf_le <file> <offset> <nbytes> -> little-endian integer
  local hx
  hx="$(od -An -tx1 -j"$2" -N"$3" -- "$1" | tr -d ' \n')"
  [ -n "$hx" ] || return 1
  local v="" i
  for (( i=$(( ${#hx} / 2 )); i>0; i-- )); do v="$v${hx:$(( (i-1)*2 )):2}"; done
  printf '%s' "$((16#$v))"
}
elf_gate() {
  local f="$1" hdr class etype machine phoff phentsize phnum i hx
  hdr="$(od -An -tx1 -j0 -N64 -- "$f" | tr -d ' \n')"
  [ "${#hdr}" -ge 128 ] || die "artifact too short to be an ELF header"
  class="${hdr:8:2}"
  [ "$class" = "02" ] || die "artifact is not ELF64 (class byte $class)"
  etype="$(elf_le "$f" 16 2)" || die "cannot read ELF e_type"
  machine="$(elf_le "$f" 18 2)" || die "cannot read ELF e_machine"
  [ "$machine" = 62 ] || die "ELF machine is $machine, not x86-64 (62)"
  case "$etype" in
    2) return 0 ;;  # ET_EXEC: a runnable executable
    3) ;;           # ET_DYN: acceptable only as a PIE (PT_INTERP required)
    1) die "ELF type ET_REL (relocatable object) is not a runnable binary" ;;
    *) die "ELF type $etype is neither ET_EXEC nor ET_DYN" ;;
  esac
  phoff="$(elf_le "$f" 32 8)"; phentsize="$(elf_le "$f" 54 2)"; phnum="$(elf_le "$f" 56 2)"
  if [ "$phnum" -lt 1 ] || [ "$phentsize" -lt 4 ]; then
    die "ET_DYN artifact without PT_INTERP is a shared library, not a PIE executable"
  fi
  [ "$phnum" -lt 1024 ] || die "ET_DYN artifact has implausible program headers (phnum=$phnum)"
  for (( i=0; i<phnum; i++ )); do
    hx="$(od -An -tx1 -j"$((phoff + i * phentsize))" -N4 -- "$f" | tr -d ' \n')"
    [ "${hx:0:2}" = "03" ] && return 0   # p_type == PT_INTERP
  done
  die "ET_DYN artifact without PT_INTERP is a shared library, not a PIE executable"
}

# PREBUILT_BIN is opt-in for target-architecture builds (e.g. an amd64 builder
# feeding an amd64 runtime). The artifact must be bound by a trusted manifest
# to the exact merged SHA, its SHA-256, and the Linux x86-64 architecture;
# the manifest alone is not trusted — a private snapshot of the artifact is
# taken FIRST (umask 077, mktemp -d), the snapshot's own bytes are hashed and
# checked with file(1) (-b: content only, never the filename, so a file named
# "...ELF x86-64..." cannot fool the check), and the verified immutable
# snapshot copy is what gets uploaded — the original path is never reopened
# after the snapshot (no TOCTOU window).
verify_prebuilt() {
  [ -n "$PREBUILT_MANIFEST" ] || die "PREBUILT_BIN requires PREBUILT_MANIFEST (trusted build manifest)"
  [ -f "$PREBUILT_BIN" ] || die "PREBUILT_BIN not found: $PREBUILT_BIN"
  [ -L "$PREBUILT_BIN" ] && die "PREBUILT_BIN is a symlink; refusing"
  [ -f "$PREBUILT_MANIFEST" ] || die "PREBUILT_MANIFEST not found: $PREBUILT_MANIFEST"
  [ -L "$PREBUILT_MANIFEST" ] && die "PREBUILT_MANIFEST is a symlink; refusing"

  # Private snapshot: validate and upload EXACTLY these bytes.
  SNAP_OLD_UMASK="$(umask)"; umask 077
  SNAP_DIR="$(mktemp -d)"
  cp "$PREBUILT_BIN" "$SNAP_DIR/$BINARY_NAME"
  cp "$PREBUILT_MANIFEST" "$SNAP_DIR/manifest.env"
  umask "$SNAP_OLD_UMASK"
  SNAP_BIN="$SNAP_DIR/$BINARY_NAME"
  SNAP_MANIFEST="$SNAP_DIR/manifest.env"
  trap 'rm -rf "$SNAP_DIR"' EXIT

  m_sha=""; m_sum=""; m_arch=""; m_os=""
  PREV_SHA=""; PREV_SUM=""; PREV_ARCH=""; PREV_OS=""
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      GIT_SHA=*)        m_sha=${line#GIT_SHA=};        [ -z "$PREV_SHA" ] || die "duplicate GIT_SHA in manifest"; PREV_SHA=1 ;;
      ARTIFACT_SHA256=*) m_sum=${line#ARTIFACT_SHA256=}; [ -z "$PREV_SUM" ] || die "duplicate ARTIFACT_SHA256 in manifest"; PREV_SUM=1 ;;
      ARCH=*)           m_arch=${line#ARCH=};          [ -z "$PREV_ARCH" ] || die "duplicate ARCH in manifest"; PREV_ARCH=1 ;;
      OS=*)             m_os=${line#OS=};              [ -z "$PREV_OS" ] || die "duplicate OS in manifest"; PREV_OS=1 ;;
      RUSTC=*|CARGO=*|BUILDER=*|BUILT_AT=*|TESTS=*|BUILD_ELAPSED_S=*|TEST_ELAPSED_S=*) : ;;
      *) die "manifest line not allowed in a trusted manifest: $line" ;;
    esac
  done < "$SNAP_MANIFEST"

  [ -n "$m_sha" ] || die "manifest is missing GIT_SHA"
  printf '%s' "$m_sha" | grep -Eq '^[0-9a-f]{40}$' || die "manifest GIT_SHA is not a full 40-hex commit SHA"
  FULL_SHA="$(git -C "$REPO_DIR" rev-parse "${SHA}^{commit}")"
  [ "$FULL_SHA" = "$m_sha" ] || die "manifest GIT_SHA ($m_sha) does not match the deploy SHA ($FULL_SHA)"
  [ -n "$m_sum" ] || die "manifest is missing ARTIFACT_SHA256"
  printf '%s' "$m_sum" | grep -Eq '^[0-9a-f]{64}$' || die "manifest ARTIFACT_SHA256 is not a 64-hex digest"
  [ "$m_arch" = "x86-64" ] || die "manifest ARCH must be x86-64 (got '$m_arch')"
  [ "$m_os" = "Linux" ] || die "manifest OS must be Linux (got '$m_os')"

  SUM="$(sha256_file "$SNAP_BIN")"
  [ "$SUM" = "$m_sum" ] || die "artifact sha256 ($SUM) does not match manifest ARTIFACT_SHA256 ($m_sum)"
  # -b reports the CONTENT only; a filename containing "ELF x86-64" cannot
  # satisfy this check.
  FILE_OUT="$(LC_ALL=C file -b -- "$SNAP_BIN")"
  case "$FILE_OUT" in "ELF 64-bit"*) ;; *) die "PREBUILT_BIN is not an ELF 64-bit binary: $FILE_OUT" ;; esac
  case "$FILE_OUT" in *x86-64*) ;; *) die "PREBUILT_BIN architecture is not x86-64: $FILE_OUT" ;; esac
  # file(1) strings can be stubbed, truncated, or generic — the ELF header
  # bytes are authoritative. Accept only ET_EXEC, or ET_DYN with a PT_INTERP
  # program header (a PIE executable); reject ET_REL objects and DYN shared
  # libraries, which are not runnable binaries.
  elf_gate "$SNAP_BIN"
}

if [ -n "$PREBUILT_BIN" ]; then
  verify_prebuilt
  BIN="$SNAP_BIN"
  log "PREBUILT_BIN mode: local build and tests SKIPPED; artifact=$PREBUILT_BIN manifest=$PREBUILT_MANIFEST sha256=$SUM"
else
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
fi
log "binary sha256: $SUM"

if [ "$DRY_RUN" = 1 ]; then
  log "dry-run: would transfer $BINARY_NAME ($SUM) to $TRADER_HOST:$INSTALL_DIR and install"
  exit 0
fi

# ---- transfer + verified install on the runtime VM ----
# Staging is created privately on the remote: the base is owner-checked and
# must not be a symlink, permissions are 0700 (umask 077), and each run gets
# a unique mktemp directory. The install lock is owned by install.sh (a fixed,
# administrator-owned dir keyed by a hash of the canonical live path) — the
# orchestrator never names or redirects the lock. The run directory is removed
# only when the install outcome is CONFIRMED; an ambiguous outcome retains it
# for manual inspection.
REMOTE_STAGING_ROOT="${REMOTE_STAGING_ROOT:-/tmp/snap-deploy-staging}"
REMOTE_STAGING=""

fail_stage() { # confirmed failure at stage $1: clean partial staging, audit, exit
  if [ -n "$REMOTE_STAGING" ]; then
    remote_run 'rm -rf -- "$1"' "$REMOTE_STAGING" >/dev/null 2>&1 || true
  fi
  log "deploy FAILED stage=$1 sha=$SHA checksum=$SUM operator=$(whoami) rollback=none"; exit 1
}

REMOTE_STAGING=$(remote_run 'umask 077
if [ -L "$1" ]; then echo "deploy: staging root is a symlink; refusing" >&2; exit 1; fi
mkdir -p -- "$1" || exit 1
owner=$(stat -c %u "$1" 2>/dev/null || stat -f %u "$1")
[ "$owner" = "$(id -u)" ] || { echo "deploy: staging root not owned by the deploy user; refusing" >&2; exit 1; }
chmod 700 "$1" || { echo "deploy: cannot chmod staging root to 0700; refusing" >&2; exit 1; }
mode=$(stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1")
[ "$mode" = "700" ] || { echo "deploy: staging root mode is \"$mode\", expected 700; refusing" >&2; exit 1; }
mktemp -d -- "$1/run.XXXXXXXX"' "$REMOTE_STAGING_ROOT") || fail_stage transfer
[ -n "$REMOTE_STAGING" ] || fail_stage transfer

remote_copy "$BIN" "$REMOTE_STAGING/$BINARY_NAME.new" || fail_stage transfer
remote_run 'printf "%s  %s\n" "$1" "$2" > "$3"' "$SUM" "$BINARY_NAME.new" "$REMOTE_STAGING/$BINARY_NAME.new.sha256" || fail_stage transfer
remote_copy "$SCRIPT_DIR/install.sh" "$REMOTE_STAGING/install.sh" || fail_stage transfer

# install.sh acquires the canonical install lock itself and holds it through
# validation, preparation, swap, health check, and rollback.
REMOTE_OUT=$(remote_run 'export SHA="$1" INSTALL_DIR="$2" BINARY_NAME="$3" STAGING_DIR="$4" REMOTE_SUDO="$5"
export SERVICE_NAME="$6" DRAIN_TIMEOUT_SECS="$7"
export HEALTH_CHECK_SECS="$8" HEALTH_CHECK_CMD="$9"
bash "${10}" "$1"' "$SHA" "$INSTALL_DIR" "$BINARY_NAME" "$REMOTE_STAGING" "$REMOTE_SUDO" "$SERVICE_NAME" "$DRAIN_TIMEOUT_SECS" "$HEALTH_CHECK_SECS" "$HEALTH_CHECK_CMD" "$REMOTE_STAGING/install.sh" 2>&1) && RC=0 || RC=$?
echo "$REMOTE_OUT"

# Parse only the exact, allow-listed result marker; anything else is unknown.
MARKER="$(printf '%s\n' "$REMOTE_OUT" | grep -E '^INSTALL_RESULT rollback=(restored|failed|first_install_stopped|none)$' | tail -n 1 || true)"
if [ -n "$MARKER" ]; then ROLLBACK="${MARKER#INSTALL_RESULT rollback=}"; else ROLLBACK=unknown; fi

# Clean the per-run staging dir ONLY when the outcome is confirmed (install.sh
# printed its result marker, or the failure happened at a pre-install stage).
# After an ambiguous failure — crash, disconnect, killed installer — there is
# no marker: retain the staging dir for manual inspection and audit
# rollback=unknown rather than deleting evidence or claiming success.
if [ -n "$MARKER" ]; then
  remote_run 'rm -rf -- "$1"' "$REMOTE_STAGING" >/dev/null 2>&1 || true
else
  echo "deploy: outcome unknown (no result marker); retaining remote staging '$REMOTE_STAGING' for manual inspection" >&2
fi

# Success requires BOTH a zero exit and the exact success marker
# (rollback=none). A zero exit with no valid marker is NOT success: the
# outcome is unknown, the audit says so, and staging is retained above.
if [ "$RC" = 0 ] && [ "$ROLLBACK" = none ]; then
  log "deploy OK sha=$SHA checksum=$SUM operator=$(whoami) rollback=$ROLLBACK"
else
  log "deploy FAILED stage=install sha=$SHA checksum=$SUM operator=$(whoami) rollback=$ROLLBACK"
  exit 1
fi
