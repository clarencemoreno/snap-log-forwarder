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
  deploy/mvp-mac.sh staging-live SHA=<40-hex>
  deploy/mvp-mac.sh staging-drill SHA=<40-hex>
  deploy/mvp-mac.sh staging SHA=<40-hex>
  deploy/mvp-mac.sh deploy ENVIRONMENT=<staging|production> SHA=<40-hex> [LIVE=1]
  deploy/mvp-mac.sh cleanup-status ENVIRONMENT=<staging|production>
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
  if [ "$mode" = "--dry-run-only" ]; then
    build_prebuilt_artifact "$sha"
  fi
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

staging_live() {
  local sha
  sha="$(resolve_sha "${1:-}")"
  [ -n "${SNAP_DEPLOY_EVIDENCE_BUCKET:-}" ] \
    || die "SNAP_DEPLOY_EVIDENCE_BUCKET is required for live staging"
  build_prebuilt_artifact "$sha"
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
  "$WRAPPER" --sha "$sha" --environment staging
}

staging_drill() {
  local sha
  sha="$(resolve_sha "${1:-}")"
  build_prebuilt_artifact "$sha"
  export GCP_PROJECT="$MVP_PROJECT"
  export GCP_ZONE="$MVP_ZONE"
  export STAGING_INSTANCE="$MVP_STAGING_VM"
  export SERVICE_NAME="$MVP_STAGING_SERVICE"
  export INSTALL_DIR="$MVP_STAGING_INSTALL_DIR"
  export BINARY_NAME="$MVP_STAGING_BINARY"
  export REMOTE_SUDO="sudo -n"
  PREBUILT_BIN="$PREBUILT_BIN" PREBUILT_MANIFEST="$PREBUILT_MANIFEST" \
    deploy/drill-health-failure.sh
}

staging_all() {
  local sha
  sha="$(resolve_sha "${1:-}")"
  staging_readonly --preflight-only "$sha"
  staging_readonly --dry-run-only "$sha"
  staging_live "$sha"
}

cleanup_status() {
  local environment="${1:-}"
  case "$environment" in
    staging)
      host_preflight
      gcloud compute instances describe "$MVP_STAGING_VM" \
        --project="$MVP_PROJECT" --zone="$MVP_ZONE" \
        --format='value(status)'
      ;;
    production)
      host_preflight
      gcloud compute instances describe "$MVP_PRODUCTION_VM" \
        --project="$MVP_PROJECT" --zone="$MVP_ZONE" \
        --format='value(status)'
      ;;
    *)
      die "ENVIRONMENT must be staging or production"
      ;;
  esac
}

mvp_deploy() {
  local environment="${1:-}"
  local sha="${2:-}"
  case "$environment" in
    staging)
      staging_readonly --preflight-only "$sha"
      staging_readonly --dry-run-only "$sha"
      if [ "${LIVE:-0}" = 1 ]; then
        staging_live "$sha"
      else
        echo "mvp-mac: dry-run-only dispatch complete; live deployment not requested"
      fi
      ;;
    production)
      die "production MVP not enabled until tasks 2.7-2.10 and staging acceptance pass"
      ;;
    *)
      die "ENVIRONMENT must be staging or production"
      ;;
  esac
}

iap_tunnel_run() {
  local script="$1"
  shift
  local port tunnel_pid tries rc
  port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')" \
    || die "could not allocate IAP tunnel port"
  gcloud compute start-iap-tunnel "$MVP_STAGING_VM" 22 \
    --project="$MVP_PROJECT" --zone="$MVP_ZONE" \
    --local-host-port="127.0.0.1:$port" &
  tunnel_pid=$!
  tries=0
  while [ "$tries" -lt 120 ]; do
    if python3 -c "import socket,sys;s=socket.socket();s.settimeout(1);sys.exit(0 if s.connect_ex(('127.0.0.1',$port))==0 else 1)" 2>/dev/null; then
      break
    fi
    tries=$((tries + 1))
    sleep 0.25
  done
  [ "$tries" -lt 120 ] || {
    kill "$tunnel_pid" 2>/dev/null || true
    wait "$tunnel_pid" 2>/dev/null || true
    die "IAP tunnel to $MVP_STAGING_VM did not become ready"
  }
  rc=0
  printf '%s\n' "$script" | ssh -i "$SNAP_SSH_KEY_FILE" -o IdentitiesOnly=yes -o BatchMode=yes \
    -o StrictHostKeyChecking=accept-new \
    -o HostKeyAlias="$MVP_PROJECT-$MVP_ZONE-$MVP_STAGING_VM" \
    -p "$port" "$SNAP_SSH_USER@127.0.0.1" bash -s -- "$@" || rc=$?
  kill "$tunnel_pid" 2>/dev/null || true
  wait "$tunnel_pid" 2>/dev/null || true
  return "$rc"
}

iap_tunnel_copy() {
  local remote_path="$1"
  local local_path="$2"
  local port tunnel_pid rc tries
  port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')" \
    || die "could not allocate IAP tunnel port"
  gcloud compute start-iap-tunnel "$MVP_STAGING_VM" 22 \
    --project="$MVP_PROJECT" --zone="$MVP_ZONE" \
    --local-host-port="127.0.0.1:$port" &
  tunnel_pid=$!
  tries=0
  while [ "$tries" -lt 120 ]; do
    if python3 -c "import socket,sys;s=socket.socket();s.settimeout(1);sys.exit(0 if s.connect_ex(('127.0.0.1',$port))==0 else 1)" 2>/dev/null; then
      break
    fi
    tries=$((tries + 1))
    sleep 0.25
  done
  [ "$tries" -lt 120 ] || {
    kill "$tunnel_pid" 2>/dev/null || true
    wait "$tunnel_pid" 2>/dev/null || true
    die "IAP tunnel to $MVP_STAGING_VM did not become ready"
  }
  rc=0
  scp -q -i "$SNAP_SSH_KEY_FILE" -o IdentitiesOnly=yes -o BatchMode=yes \
    -o StrictHostKeyChecking=accept-new \
    -o HostKeyAlias="$MVP_PROJECT-$MVP_ZONE-$MVP_STAGING_VM" \
    -P "$port" "$SNAP_SSH_USER@127.0.0.1:$remote_path" "$local_path" || rc=$?
  kill "$tunnel_pid" 2>/dev/null || true
  wait "$tunnel_pid" 2>/dev/null || true
  return "$rc"
}

build_prebuilt_artifact() {
  local sha="$1"
  local remote_dir="/tmp/snap-mvp-artifact-$sha"
  local local_dir
  local build_script
  host_preflight
  status="$(gcloud compute instances describe "$MVP_STAGING_VM" \
    --project="$MVP_PROJECT" --zone="$MVP_ZONE" \
    --format='value(status)' 2>/dev/null)" || die "could not inspect $MVP_STAGING_VM"
  [ "$status" = RUNNING ] || die "$MVP_STAGING_VM must be RUNNING for compiler-VM build"

  read -r -d '' build_script <<'EOF' || true
set -euo pipefail
  export PATH="$HOME/.cargo/bin:$PATH"
sha="$1"
dir="/tmp/snap-mvp-artifact-$sha"
rm -rf "$dir"
mkdir -p "$dir"
git clone --quiet https://github.com/clarencemoreno/snap-log-forwarder.git "$dir/repo"
git -C "$dir/repo" checkout --detach "$sha"
git -C "$dir/repo" rev-parse HEAD | grep -Fx "$sha"
cd "$dir/repo"
cargo test --locked -- --test-threads=1
cargo build --locked --release --bin snap-log-forwarder
TESTS_SUMMARY="$dir/tests-summary.txt"
printf '%s\n' "cargo test --locked -- --test-threads=1: passed" >"$TESTS_SUMMARY"
TESTS_SUMMARY="$TESTS_SUMMARY" \
  bash deploy/make-build-manifest.sh \
  target/release/snap-log-forwarder "$sha" --out "$dir/manifest.env"
EOF
  iap_tunnel_run "$build_script" "$sha" \
    || die "compiler-VM build failed for $sha"

  local_dir="$(mktemp -d "${TMPDIR:-/tmp}/snap-mvp-mac.XXXXXXXX")"
  iap_tunnel_copy "$remote_dir/repo/target/release/snap-log-forwarder" "$local_dir/snap-log-forwarder" \
    || die "could not copy compiler-VM artifact"
  iap_tunnel_copy "$remote_dir/manifest.env" "$local_dir/manifest.env" \
    || die "could not copy compiler-VM manifest"
  export PREBUILT_BIN="$local_dir/snap-log-forwarder"
  export PREBUILT_MANIFEST="$local_dir/manifest.env"
  export MVP_LOCAL_ARTIFACT_DIR="$local_dir"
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
  staging-live)
    staging_live "${2:-}"
    ;;
  staging-drill)
    staging_drill "${2:-}"
    ;;
  staging)
    staging_all "${2:-}"
    ;;
  deploy)
    mvp_deploy "${2:-}" "${3:-}"
    ;;
  cleanup-status)
    cleanup_status "${2:-}"
    ;;
  -h|--help)
    usage
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac
