#!/usr/bin/env bash
# Local-Mac MVP mini entry points. Preflight and dry-run are read-only.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
MAP="$REPO_DIR/openspec/changes/mvp-manual-deploy/local-mac-target-map.env"
WRAPPER="$SCRIPT_DIR/cloud-shell-deploy.sh"

die() {
  echo "mvp-mac: ERROR $*" >&2
  exit 2
}

[ -f "$MAP" ] || die "missing target map: $MAP"
set -a
# shellcheck disable=SC1090
source "$MAP"
set +a

usage() {
  cat <<'EOF'
Usage:
  deploy/mvp-mac.sh host-preflight
  deploy/mvp-mac.sh staging-preflight SHA=<40-hex>
  deploy/mvp-mac.sh staging-dry-run SHA=<40-hex>
EOF
}

resolve_sha() {
  local sha="${1:-}"
  [ -n "$sha" ] || die "SHA=<full-40-hex-merged-sha> is required"
  printf '%s' "$sha" | grep -Eq '^[0-9a-f]{40}$' \
    || die "SHA must be a full 40-character lowercase hexadecimal commit"
  printf '%s' "$sha"
}

resolve_key() {
  if [ -n "${SNAP_SSH_KEY_FILE:-}" ]; then
    [ -r "$SNAP_SSH_KEY_FILE" ] \
      || die "SNAP_SSH_KEY_FILE is unreadable: $SNAP_SSH_KEY_FILE"
  else
    for key in "$HOME/.ssh/google_compute_engine" "$HOME/.ssh/id_ed25519"; do
      if [ -r "$key" ]; then
        SNAP_SSH_KEY_FILE="$key"
        break
      fi
    done
  fi
  [ -n "${SNAP_SSH_KEY_FILE:-}" ] \
    || die "no readable SSH key; checked $HOME/.ssh/google_compute_engine and $HOME/.ssh/id_ed25519"
  export SNAP_SSH_KEY_FILE
}

host_preflight() {
  [ "$(uname -s)" = "Darwin" ] || die "host-preflight requires macOS"
  for command in git gcloud python3 ssh scp; do
    command -v "$command" >/dev/null 2>&1 \
      || die "required command not found: $command"
  done
  resolve_key
  SNAP_SSH_USER="${SNAP_SSH_USER:-$MVP_SSH_USER}"
  export SNAP_SSH_USER
  gcloud config get-value project >/dev/null 2>&1 \
    || die "gcloud project configuration is unavailable"
  echo "mvp-mac: host preflight passed"
  echo "mvp-mac: project=$MVP_PROJECT zone=$MVP_ZONE transport=$MVP_SSH_TRANSPORT"
  echo "mvp-mac: ssh-user=$SNAP_SSH_USER key=$SNAP_SSH_KEY_FILE"
}

staging_readonly() {
  local mode="$1"
  local sha
  sha="$(resolve_sha "${2:-}")"
  host_preflight
  export GCP_PROJECT="$MVP_PROJECT"
  export GCP_ZONE="$MVP_ZONE"
  export STAGING_INSTANCE="$MVP_STAGING_VM"
  export SERVICE_NAME="$MVP_STAGING_SERVICE"
  export ENV_FILE="$MVP_STAGING_ENV_FILE"
  export INSTALL_DIR="$MVP_STAGING_INSTALL_DIR"
  export BINARY_NAME="$MVP_STAGING_BINARY"
  export GCL_LOG_NAME="$MVP_STAGING_GCL_LOG"
  export REMOTE_SUDO="sudo -n"
  export VERIFY_TIMEOUT_SECS="$MVP_CANARY_TIMEOUT_SECS"
  "$WRAPPER" --sha "$sha" --environment staging "$mode"
}

[ "$#" -ge 1 ] || { usage >&2; exit 2; }
case "$1" in
  host-preflight)
    host_preflight
    ;;
  staging-preflight)
    staging_readonly --preflight-only "${2:-}"
    ;;
  staging-dry-run)
    staging_readonly --dry-run-only "${2:-}"
    ;;
  -h|--help)
    usage
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac
