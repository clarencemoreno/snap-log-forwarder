#!/usr/bin/env bash
# Focused tests for the local-Mac read-only MVP entry points.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$HERE/../.." && pwd)"
SCRIPT="$REPO_DIR/deploy/mvp-mac.sh"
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
    return 0
  fi
  if grep -Fq -- "$expected" "$WORK/out"; then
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
echo "ok mvp-mac script syntax"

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
echo Darwin
EOF
cat >"$WORK/fakebin/gcloud" <<'EOF'
#!/usr/bin/env bash
echo portfolio-manager-485109
EOF
chmod +x "$WORK/fakebin/uname" "$WORK/fakebin/gcloud"

env -u SNAP_SSH_KEY_FILE HOME="$WORK/emptyhome" \
  PATH="$WORK/fakebin:$PATH" SNAP_SSH_USER=operator \
  "$SCRIPT" host-preflight >"$WORK/host.out" 2>&1
if grep -Fq "mvp-mac: host preflight passed" "$WORK/host.out"; then
  PASS=$((PASS + 1))
  echo "ok mac host preflight passes with fallback key"
else
  echo "FAIL mac host preflight output" >&2
  cat "$WORK/host.out" >&2
  FAILS=$((FAILS + 1))
fi

check_failure "staging-preflight" \
  "unknown subcommand does not execute" \
  "$SCRIPT" staging-preflight-bad

if grep -Fq 'export MVP_MAC_ARTIFACT_HOOK="$SCRIPT_DIR/mvp-mac-build-hook.sh"' "$SCRIPT"; then
  echo "ok live Mac remote build delegates to guarded wrapper hook"
  PASS=$((PASS + 1))
else
  echo "FAIL live Mac hook export missing" >&2
  FAILS=$((FAILS + 1))
fi

"$SCRIPT" --help >"$WORK/help.out" 2>&1 || true
for entry in staging-live staging-drill staging; do
  if grep -Fq "$entry" "$WORK/help.out"; then
    PASS=$((PASS + 1))
  else
    echo "FAIL help missing $entry" >&2
    FAILS=$((FAILS + 1))
  fi
done

check_failure "ENVIRONMENT must be staging or production" \
  "dispatcher rejects unknown environment" \
  "$SCRIPT" deploy unknown 1111111111111111111111111111111111111111

check_failure "production MVP not enabled" \
  "dispatcher refuses production before later mini targets exist" \
  env LIVE=0 "$SCRIPT" deploy production 1111111111111111111111111111111111111111

if [ "$FAILS" -ne 0 ]; then
  echo "FAIL test-mvp-mac: $FAILS failed, $PASS passed" >&2
  exit 1
fi
echo "PASS test-mvp-mac: $PASS passed"
