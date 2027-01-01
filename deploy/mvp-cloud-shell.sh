#!/usr/bin/env bash
# Separate Cloud Shell MVP entry points for setup and read-only checks.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"
MAP="$REPO_DIR/openspec/changes/mvp-manual-deploy/cloud-shell-target-map.env"
WRAPPER="$SCRIPT_DIR/cloud-shell-deploy.sh"

die() {
  echo "mvp-cloud-shell: ERROR $*" >&2
  exit 2
}

[ -f "$MAP" ] || die "missing target map: $MAP"
set -a
# shellcheck disable=SC1090
source "$MAP"
set +a

resolve_sha() {
  local sha="${1:-}"
  [ -n "$sha" ] || die "SHA=<full-40-hex-merged-sha> is required"
  printf '%s' "$sha" | grep -Eq '^[0-9a-f]{40}$' \
    || die "SHA must be a full 40-character lowercase hexadecimal commit"
  printf '%s' "$sha"
}

host_preflight() {
  [ "$(uname -s)" = Linux ] || die "Cloud Shell host-preflight requires Linux"
  for command in git gcloud python3 ssh scp bash; do
    command -v "$command" >/dev/null 2>&1 \
      || die "required command not found: $command"
  done
  if [ -n "${SNAP_SSH_KEY_FILE:-}" ]; then
    [ -r "$SNAP_SSH_KEY_FILE" ] \
      || die "SNAP_SSH_KEY_FILE is unreadable: $SNAP_SSH_KEY_FILE"
  else
    for key in "$HOME/.ssh/google_compute_engine" "$HOME/.ssh/id_ed25519"; do
      if [ -r "$key" ]; then
        export SNAP_SSH_KEY_FILE="$key"
        break
      fi
    done
  fi
  [ -n "${SNAP_SSH_KEY_FILE:-}" ] \
    || die "no readable SSH key; checked $HOME/.ssh/google_compute_engine and $HOME/.ssh/id_ed25519"
  SNAP_SSH_USER="${SNAP_SSH_USER:-$MVP_SSH_USER}"
  export SNAP_SSH_USER
  gcloud config get-value project >/dev/null 2>&1 \
    || die "gcloud project configuration is unavailable"
  echo "mvp-cloud-shell: host preflight passed"
  echo "mvp-cloud-shell: project=$MVP_PROJECT zone=$MVP_ZONE transport=$MVP_SSH_TRANSPORT"
  echo "mvp-cloud-shell: ssh-user=$SNAP_SSH_USER key=$SNAP_SSH_KEY_FILE"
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

usage() {
  cat <<'EOF'
Usage:
  deploy/mvp-cloud-shell.sh host-preflight
  deploy/mvp-cloud-shell.sh staging-preflight SHA=<40-hex>
  deploy/mvp-cloud-shell.sh staging-dry-run SHA=<40-hex>
  deploy/mvp-cloud-shell.sh deploy ENVIRONMENT=<staging|production> SHA=<40-hex>
  deploy/mvp-cloud-shell.sh production-preflight
  deploy/mvp-cloud-shell.sh production-dry-run SHA=<40-hex>
  deploy/mvp-cloud-shell.sh production-live SHA=<40-hex>
EOF
}

production_preflight() {
  host_preflight
  deploy/migrate-production-contract.sh --preflight-only
}

production_dry_run() {
  local sha
  sha="$(resolve_sha "${1:-}")"
  host_preflight
  deploy/migrate-production-contract.sh --dry-run
  export GCP_PROJECT="$MVP_PROJECT"
  export GCP_ZONE="$MVP_ZONE"
  export PRODUCTION_INSTANCE="$MVP_PRODUCTION_VM"
  export SERVICE_NAME="$MVP_PRODUCTION_SERVICE"
  export ENV_FILE="$MVP_PRODUCTION_ENV_FILE"
  export INSTALL_DIR="$MVP_PRODUCTION_INSTALL_DIR"
  export BINARY_NAME="$MVP_PRODUCTION_BINARY"
  export GCL_LOG_NAME="$MVP_PRODUCTION_GCL_LOG"
  export REMOTE_SUDO="sudo -n"
  export VERIFY_TIMEOUT_SECS="$MVP_CANARY_TIMEOUT_SECS"
  "$WRAPPER" --sha "$sha" --environment production --dry-run-only
}

production_live() {
  local sha
  sha="$(resolve_sha "${1:-}")"
  [ -n "${CONFIRM_PRODUCTION_MIGRATION:-}" ] \
    || die "migration approval is required before live production"
  [ -n "${CONFIRM_PRODUCTION:-}" ] \
    || die "live-production approval is required"
  [ -n "${SNAP_DEPLOY_EVIDENCE_BUCKET:-}" ] \
    || die "SNAP_DEPLOY_EVIDENCE_BUCKET is required"
  host_preflight
  production_dry_run "$sha"
  deploy/migrate-production-contract.sh --apply
  export GCP_PROJECT="$MVP_PROJECT"
  export GCP_ZONE="$MVP_ZONE"
  export PRODUCTION_INSTANCE="$MVP_PRODUCTION_VM"
  export SERVICE_NAME="$MVP_PRODUCTION_SERVICE"
  export ENV_FILE="$MVP_PRODUCTION_ENV_FILE"
  export INSTALL_DIR="$MVP_PRODUCTION_INSTALL_DIR"
  export BINARY_NAME="$MVP_PRODUCTION_BINARY"
  export GCL_LOG_NAME="$MVP_PRODUCTION_GCL_LOG"
  export REMOTE_SUDO="sudo -n"
  export VERIFY_TIMEOUT_SECS="$MVP_CANARY_TIMEOUT_SECS"
  "$WRAPPER" --sha "$sha" --environment production --confirm-production
}

cloud_shell_deploy() {
  local environment="${1:-}"
  local sha="${2:-}"
  sha="$(resolve_sha "$sha")"
  case "$environment" in
    staging)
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
      if [ "${LIVE:-0}" = 1 ]; then
        [ -n "${SNAP_DEPLOY_EVIDENCE_BUCKET:-}" ] \
          || die "SNAP_DEPLOY_EVIDENCE_BUCKET is required for live staging"
        "$WRAPPER" --sha "$sha" --environment staging
      else
        "$WRAPPER" --sha "$sha" --environment staging --preflight-only
        "$WRAPPER" --sha "$sha" --environment staging --dry-run-only
      fi
      ;;
    production)
      host_preflight
      if [ "${LIVE:-0}" = 1 ]; then
        production_live "$sha"
      else
        production_dry_run "$sha"
      fi
      ;;
    *)
      die "ENVIRONMENT must be staging or production"
      ;;
  esac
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
  deploy)
    cloud_shell_deploy "${2:-}" "${3:-}"
    ;;
  production-preflight)
    production_preflight
    ;;
  production-dry-run)
    production_dry_run "${2:-}"
    ;;
  production-live)
    production_live "${2:-}"
    ;;
  -h|--help)
    usage
    ;;
  *)
    die "unknown subcommand: $1"
    ;;
esac
