#!/usr/bin/env bash
# Focused no-VM tests for Cloud Shell MVP entry points.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$HERE/../.." && pwd)"
SCRIPT="$REPO_DIR/deploy/mvp-cloud-shell.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
PASS=0
FAILS=0

check_failure() {
  local expected="$1"
  local message="$2"
  shift 2
  if "$@" >"$WORK/out" 2>&1; then
    echo "FAIL $message: unexpectedly succeeded" >&2
    FAILS=$((FAILS + 1))
  elif grep -Fq -- "$expected" "$WORK/out"; then
    PASS=$((PASS + 1))
    echo "ok $message"
  else
    echo "FAIL $message: missing '$expected'" >&2
    cat "$WORK/out" >&2
    FAILS=$((FAILS + 1))
  fi
}

bash -n "$SCRIPT"
PASS=$((PASS + 1))
echo "ok mvp-cloud-shell script syntax"

check_failure "SHA=<full-40-hex-merged-sha> is required" \
  "staging preflight requires SHA" \
  "$SCRIPT" staging-preflight

check_failure "SHA must be a full 40-character" \
  "staging dry-run rejects short SHA" \
  env -u SNAP_SSH_KEY_FILE HOME="$WORK/emptyhome" \
  "$SCRIPT" staging-dry-run abc

mkdir -p "$WORK/fakebin" "$WORK/emptyhome/.ssh"
touch "$WORK/emptyhome/.ssh/google_compute_engine"
cat >"$WORK/fakebin/uname" <<'EOF'
#!/usr/bin/env bash
echo Linux
EOF
cat >"$WORK/fakebin/gcloud" <<'EOF'
#!/usr/bin/env bash
echo portfolio-manager-485109
EOF
chmod +x "$WORK/fakebin/uname" "$WORK/fakebin/gcloud"

env -u SNAP_SSH_KEY_FILE HOME="$WORK/emptyhome" \
  PATH="$WORK/fakebin:$PATH" SNAP_SSH_USER=operator \
  "$SCRIPT" host-preflight >"$WORK/host.out" 2>&1
if grep -Fq "mvp-cloud-shell: host preflight passed" "$WORK/host.out"; then
  PASS=$((PASS + 1))
  echo "ok Cloud Shell host preflight passes with fallback key"
else
  echo "FAIL Cloud Shell host preflight output" >&2
  cat "$WORK/host.out" >&2
  FAILS=$((FAILS + 1))
fi

check_failure "unknown subcommand" \
  "unknown subcommand does not execute" \
  "$SCRIPT" unknown

check_failure "production MVP not enabled" \
  "Cloud Shell production dispatch refuses by default" \
  "$SCRIPT" deploy production 1111111111111111111111111111111111111111

check_failure "ENVIRONMENT must be staging or production" \
  "dispatcher rejects unknown Cloud Shell environment" \
  "$SCRIPT" deploy unknown 1111111111111111111111111111111111111111

check_failure "production MVP not enabled" \
  "dispatcher refuses production by default" \
  "$SCRIPT" deploy production 1111111111111111111111111111111111111111

if [ "$FAILS" -ne 0 ]; then
  echo "FAIL test-mvp-cloud-shell: $FAILS failed, $PASS passed" >&2
  exit 1
fi
echo "PASS test-mvp-cloud-shell: $PASS passed"
