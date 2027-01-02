#!/usr/bin/env bash
# Run compiler-VM build only after the caller acquired and verified the Snap
# staging reservation and lifecycle. This hook is invoked by the guarded wrapper.
set -euo pipefail

SHA="${1:-}"
[ "$(printf '%s' "$SHA" | grep -Ec '^[0-9a-f]{40}$')" = 1 ] \
  || { echo "hook: full lowercase SHA required" >&2; exit 2; }

PROJECT="${GCP_PROJECT:-portfolio-manager-485109}"
ZONE="${GCP_ZONE:-us-central1-a}"
INSTANCE="${STAGING_INSTANCE:-titan-compiler-vm}"
SSH_USER="${SNAP_SSH_USER:-clydemoreno_gmail_com}"
KEY_FILE="${SNAP_SSH_KEY_FILE:-}"
if [ -z "$KEY_FILE" ]; then
  for candidate in "$HOME/.ssh/google_compute_engine" "$HOME/.ssh/id_ed25519"; do
    [ -r "$candidate" ] && { KEY_FILE="$candidate"; break; }
  done
fi
[ -n "$KEY_FILE" ] && [ -r "$KEY_FILE" ] \
  || { echo "hook: readable pre-authorized SSH key required" >&2; exit 2; }

port="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')" \
  || { echo "hook: could not allocate IAP port" >&2; exit 2; }
gcloud compute start-iap-tunnel "$INSTANCE" 22 \
  --project="$PROJECT" --zone="$ZONE" \
  --local-host-port="127.0.0.1:$port" >/dev/null 2>&1 &
tunnel_pid=$!
tries=0
while [ "$tries" -lt 240 ]; do
  if python3 -c "import socket;s=socket.socket();s.settimeout(1);raise SystemExit(0 if s.connect_ex(('127.0.0.1',$port))==0 else 1)" 2>/dev/null; then
    break
  fi
  tries=$((tries + 1))
  sleep 0.25
done
[ "$tries" -lt 240 ] || {
  kill "$tunnel_pid" 2>/dev/null || true
  wait "$tunnel_pid" 2>/dev/null || true
  echo "hook: IAP/SSH readiness failed" >&2
  exit 2
}

remote_dir="/tmp/snap-mvp-artifact-$SHA"
read -r -d '' build_script <<'EOF' || true
set -euo pipefail
export PATH="$HOME/.cargo/bin:$PATH"
sha="$1"
dir="$2"
rm -rf -- "$dir"
mkdir -p -- "$dir"
git clone --quiet https://github.com/clarencemoreno/snap-log-forwarder.git "$dir/repo"
git -C "$dir/repo" checkout --detach "$sha"
git -C "$dir/repo" rev-parse HEAD | grep -Fx "$sha"
cd "$dir/repo"
cargo test --locked -- --test-threads=1
cargo build --locked --release --bin snap-log-forwarder
printf '%s\n' 'cargo test --locked -- --test-threads=1: passed' >"$dir/tests-summary.txt"
TESTS_SUMMARY="$dir/tests-summary.txt" bash deploy/make-build-manifest.sh \
  target/release/snap-log-forwarder "$sha" --out "$dir/manifest.env"
EOF
printf '%s\n' "$build_script" \
  | ssh -i "$KEY_FILE" -o IdentitiesOnly=yes -o BatchMode=yes \
      -o StrictHostKeyChecking=accept-new \
      -o HostKeyAlias="$PROJECT-$ZONE-$INSTANCE" \
      -p "$port" "$SSH_USER@127.0.0.1" bash -s -- "$SHA" "$remote_dir" \
  || {
    kill "$tunnel_pid" 2>/dev/null || true
    wait "$tunnel_pid" 2>/dev/null || true
    echo "hook: compiler build failed" >&2
    exit 2
  }

kill "$tunnel_pid" 2>/dev/null || true
wait "$tunnel_pid" 2>/dev/null || true

local_dir="$(mktemp -d "${TMPDIR:-/tmp}/snap-mvp-mac.XXXXXXXX")"
umask 077
port="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')" \
  || exit 2
gcloud compute start-iap-tunnel "$INSTANCE" 22 \
  --project="$PROJECT" --zone="$ZONE" \
  --local-host-port="127.0.0.1:$port" >/dev/null 2>&1 &
tunnel_pid=$!
tries=0
while [ "$tries" -lt 240 ]; do
  if python3 -c "import socket;s=socket.socket();s.settimeout(1);raise SystemExit(0 if s.connect_ex(('127.0.0.1',$port))==0 else 1)" 2>/dev/null; then
    break
  fi
  tries=$((tries + 1))
  sleep 0.25
done
[ "$tries" -lt 240 ] || exit 2

scp -q -i "$KEY_FILE" -o IdentitiesOnly=yes -o BatchMode=yes \
  -o StrictHostKeyChecking=accept-new \
  -o HostKeyAlias="$PROJECT-$ZONE-$INSTANCE" \
  -P "$port" "$SSH_USER@127.0.0.1:$remote_dir/repo/target/release/snap-log-forwarder" \
  "$local_dir/snap-log-forwarder" \
  || exit 2
scp -q -i "$KEY_FILE" -o IdentitiesOnly=yes -o BatchMode=yes \
  -o StrictHostKeyChecking=accept-new \
  -o HostKeyAlias="$PROJECT-$ZONE-$INSTANCE" \
  -P "$port" "$SSH_USER@127.0.0.1:$remote_dir/manifest.env" \
  "$local_dir/manifest.env" \
  || exit 2

kill "$tunnel_pid" 2>/dev/null || true
wait "$tunnel_pid" 2>/dev/null || true

printf '%s\n%s\n' "$local_dir/snap-log-forwarder" "$local_dir/manifest.env"
