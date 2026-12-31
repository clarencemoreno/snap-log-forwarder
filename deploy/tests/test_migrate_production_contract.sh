#!/usr/bin/env bash
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$HERE/../.." && pwd)"
SCRIPT="$REPO_DIR/deploy/migrate-production-contract.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
PASS=0
FAILS=0

check() {
  local name="$1"
  shift
  if "$@" >"$WORK/out" 2>&1; then
    echo "ok $name"
    PASS=$((PASS + 1))
  else
    echo "FAIL $name" >&2
    cat "$WORK/out" >&2
    FAILS=$((FAILS + 1))
  fi
}

check_failure() {
  local name="$1"
  shift
  if "$@" >"$WORK/out" 2>&1; then
    echo "FAIL $name: unexpectedly succeeded" >&2
    cat "$WORK/out" >&2
    FAILS=$((FAILS + 1))
  else
    echo "ok $name"
    PASS=$((PASS + 1))
  fi
}

mkdir -p "$WORK/bin" "$WORK/etc/snap" "$WORK/etc/systemd/system" "$WORK/etc/default" \
  "$WORK/usr/local/bin" "$WORK/var/lib/snap-log-forwarder" "$WORK/run/lock" "$WORK/etc/tmpfiles.d"

cat >"$WORK/etc/default/snap-log-forwarder" <<'EOF'
SINK_PROVIDER=gcp
SOURCE_PATHS=/var/lib/snap-log-forwarder/incoming/app.jsonl
GCL_PROJECT_ID=portfolio-manager-485109
GCL_LOG_NAME=snap-log-forwarder
CHECKPOINT_PATH=FAKE_CHECKPOINT
STARTUP_POLICY=backfill
GCL_RESOURCE_TYPE=global
EOF
cat >"$WORK/etc/systemd/system/snap-log-forwarder.service" <<'EOF'
[Unit]
Wants=network-online.target
After=network-online.target
[Service]
User=clydemoreno_gmail_com
Group=clydemoreno_gmail_com
EnvironmentFile=/etc/default/snap-log-forwarder
ExecStart=/usr/local/bin/snap-log-forwarder
Restart=on-failure
RestartSec=5s
KillSignal=SIGINT
TimeoutStopSec=45s
NoNewPrivileges=true
[Install]
WantedBy=multi-user.target
EOF
printf 'legacy-binary\n' >"$WORK/usr/local/bin/snap-log-forwarder"
touch "$WORK/var/lib/snap-log-forwarder/checkpoints.json"
awk -v checkpoint="$WORK/var/lib/snap-log-forwarder/checkpoints.json" \
  '{ if ($0 == "CHECKPOINT_PATH=FAKE_CHECKPOINT") print "CHECKPOINT_PATH=" checkpoint; else print }' \
  "$WORK/etc/default/snap-log-forwarder" >"$WORK/etc/default/snap-log-forwarder.tmp"
mv "$WORK/etc/default/snap-log-forwarder.tmp" "$WORK/etc/default/snap-log-forwarder"

cat >"$WORK/bin/sudo" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "-n" ]; then shift; fi
exec "$@"
EOF
chmod +x "$WORK/bin/sudo"

cat >"$WORK/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  show)
    shift
    case "${1:-}" in
      -p)
        shift
        key="${1:-}"
        case "$key" in
          ActiveState) echo active ;;
          ExecStart) echo "{ path=/usr/local/bin/snap-log-forwarder ; argv[]=/usr/local/bin/snap-log-forwarder }" ;;
          EnvironmentFiles) echo "/etc/default/snap-log-forwarder (ignore_errors=no)" ;;
          MainPID) echo 12345 ;;
          *) echo "" ;;
        esac
        ;;
    esac
    ;;
  daemon-reload) exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$WORK/bin/systemctl"

cat >"$WORK/bin/sha256sum" <<'EOF'
#!/usr/bin/env bash
printf 'e5b0fce3c64aba66b4524bc4dbce1b4d3009e1333f5014ea0d1313d31c0a3604  %s\n' "${2:-${1:-}}"
EOF
chmod +x "$WORK/bin/sha256sum"

cat >"$WORK/bin/install" <<'EOF'
#!/usr/bin/env bash
set -e
for arg in "$@"; do
  case "$arg" in
    -d) ;;
    -o|-g|-m) ;;
    -*|root|0755|0666) ;;
    *) mkdir -p "$arg" ;;
  esac
done
exit 0
EOF
chmod +x "$WORK/bin/install"

cat >"$WORK/bin/ln" <<'EOF'
#!/usr/bin/env bash
set -e
args=()
for arg in "$@"; do
  case "$arg" in
    -T|-n|--|*) [ "$arg" = "-T" ] || [ "$arg" = "-n" ] || [ "$arg" = "--" ] || args+=("$arg") ;;
  esac
done
/bin/cp -f "${args[0]}" "${args[1]}"
EOF
chmod +x "$WORK/bin/ln"

cat >"$WORK/bin/mv" <<'EOF'
#!/usr/bin/env bash
set -e
args=()
for arg in "$@"; do
  case "$arg" in
    -T|--|*) [ "$arg" = "-T" ] || [ "$arg" = "--" ] || args+=("$arg") ;;
  esac
done
/bin/mv -f "${args[0]}" "${args[1]}"
EOF
chmod +x "$WORK/bin/mv"

cat >"$WORK/bin/systemd-tmpfiles" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$WORK/bin/systemd-tmpfiles"

cat >"$WORK/bin/systemd-analyze" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$WORK/bin/systemd-analyze"

cat >"$WORK/bin/flock" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$WORK/bin/flock"

export PATH="$WORK/bin:$PATH"
export SUDO="$WORK/bin/sudo -n"
export SERVICE_NAME=snap-log-forwarder
export LEGACY_UNIT="$WORK/etc/systemd/system/snap-log-forwarder.service"
export LEGACY_ENV="$WORK/etc/default/snap-log-forwarder"
export LEGACY_BIN="$WORK/usr/local/bin/snap-log-forwarder"
export NEW_ENV="$WORK/etc/snap/env"
export NEW_DIR="$WORK/opt/snap"
export NEW_BIN="$WORK/opt/snap/snap-log-forwarder"
export LOCK_DIR="$WORK/run/lock/snap-deploy"
export TMPFILES_CONF="$WORK/etc/tmpfiles.d/snap-deploy.conf"

check "preflight-only passes" "$SCRIPT" --preflight-only
check "dry-run passes" "$SCRIPT" --dry-run

check_failure "apply requires explicit confirmation" \
  env -u CONFIRM_PRODUCTION_MIGRATION "$SCRIPT" --apply

cp "$WORK/etc/default/snap-log-forwarder" "$WORK/etc/default/snap-log-forwarder.good"
printf 'CLOUD_LOG_API_KEY=secret\n' >>"$WORK/etc/default/snap-log-forwarder"
check_failure "legacy key refuses migration" "$SCRIPT" --dry-run
mv "$WORK/etc/default/snap-log-forwarder.good" "$WORK/etc/default/snap-log-forwarder"

rm -f "$WORK/var/lib/snap-log-forwarder/checkpoints.json"
check_failure "missing checkpoint refuses migration" "$SCRIPT" --dry-run

touch "$WORK/var/lib/snap-log-forwarder/checkpoints.json"
if printf 'MIGRATE\n' | env CONFIRM_PRODUCTION_MIGRATION=1 \
  SUDO="$WORK/bin/sudo -n" SERVICE_NAME=snap-log-forwarder \
  LEGACY_UNIT="$WORK/etc/systemd/system/snap-log-forwarder.service" \
  LEGACY_ENV="$WORK/etc/default/snap-log-forwarder" \
  LEGACY_BIN="$WORK/usr/local/bin/snap-log-forwarder" \
  NEW_ENV="$WORK/etc/snap/env" NEW_DIR="$WORK/opt/snap" \
  NEW_BIN="$WORK/opt/snap/snap-log-forwarder" \
  LOCK_DIR="$WORK/run/lock/snap-deploy" \
  TMPFILES_CONF="$WORK/etc/tmpfiles.d/snap-deploy.conf" \
  "$SCRIPT" --apply >"$WORK/apply.out" 2>&1; then
  if [ -f "$WORK/etc/snap/env" ] && [ -f "$WORK/opt/snap/snap-log-forwarder" ]; then
    echo "ok apply publishes forward-only contract"
    PASS=$((PASS + 1))
  else
    echo "FAIL apply did not publish contract" >&2
    cat "$WORK/apply.out" >&2
    FAILS=$((FAILS + 1))
  fi
else
  echo "FAIL apply unexpectedly refused" >&2
  cat "$WORK/apply.out" >&2
  FAILS=$((FAILS + 1))
fi

if [ "$FAILS" -ne 0 ]; then
  echo "FAIL test_migrate_production_contract: $FAILS failed, $PASS passed" >&2
  exit 1
fi
echo "PASS test_migrate_production_contract: $PASS passed"
